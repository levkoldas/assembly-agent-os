; sha256.asm - SHA-256 compression and streaming hash.
;
; Moved from crypto.asm so hashing, HMAC/HKDF and transport consumers share one
; implementation and constant table. Public entry points are declared in
; sha256.inc. All state is caller-owned.

format ELF64
use64

include 'sha256.inc'
include '../../defs.inc'

section '.text' executable

public crypto_sha256_init
public crypto_sha256_update
public crypto_sha256_final
public crypto_sha256

; ---------------------------------------------------------------- SHA-256 ---

; crypto_sha256_init - initialise a SHA-256 context.
; in:  RDI = context (112 bytes), ESI = caps (defs.inc CAP_*: CAP_SHA
;      selects the SHA-extension kernel; 0 the portable one)
; out: EAX = 0, or 1 if RDI is NULL
; clobbers: RAX
crypto_sha256_init:
    test rdi, rdi
    jz .err
    mov eax, 0x6a09e667
    mov [rdi + 0], eax
    mov eax, 0xbb67ae85
    mov [rdi + 4], eax
    mov eax, 0x3c6ef372
    mov [rdi + 8], eax
    mov eax, 0xa54ff53a
    mov [rdi + 12], eax
    mov eax, 0x510e527f
    mov [rdi + 16], eax
    mov eax, 0x9b05688c
    mov [rdi + 20], eax
    mov eax, 0x1f83d9ab
    mov [rdi + 24], eax
    mov eax, 0x5be0cd19
    mov [rdi + 28], eax
    mov qword [rdi + SHA256_CTX_LEN], 0
    mov dword [rdi + SHA256_CTX_BUFLEN], 0
    mov [rdi + SHA256_CTX_CAPS], esi
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; sha256_compress_ni(rdi = state, rsi = block): FIPS 180-4 compression with
; the SHA extensions (CAP_SHA): SHA256RNDS2 runs two rounds on the
; ABEF / CDGH state halves, SHA256MSG1 / MSG2 extend the schedule (Intel,
; "Intel SHA Extensions", 2013).  Same result as the scalar transcription.
sha256_compress_ni:
    movdqu xmm1, [rdi]              ; DCBA
    movdqu xmm2, [rdi + 16]         ; HGFE
    pshufd xmm1, xmm1, 0xB1         ; CDAB
    pshufd xmm2, xmm2, 0x1B         ; EFGH
    movdqa xmm7, xmm1
    palignr xmm1, xmm2, 8           ; ABEF
    pblendw xmm2, xmm7, 0xF0        ; CDGH
    movdqa xmm8, [sha256_bswap]
    movdqa xmm9, xmm1
    movdqa xmm10, xmm2
    movdqu xmm3, [rsi + 0]
    pshufb xmm3, xmm8
    movdqa xmm0, xmm3
    paddd xmm0, [sha256_k + 0]
    sha256rnds2 xmm2, xmm1
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    movdqu xmm4, [rsi + 16]
    pshufb xmm4, xmm8
    movdqa xmm0, xmm4
    paddd xmm0, [sha256_k + 16]
    sha256rnds2 xmm2, xmm1
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm3, xmm4
    movdqu xmm5, [rsi + 32]
    pshufb xmm5, xmm8
    movdqa xmm0, xmm5
    paddd xmm0, [sha256_k + 32]
    sha256rnds2 xmm2, xmm1
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm4, xmm5
    movdqu xmm6, [rsi + 48]
    pshufb xmm6, xmm8
    movdqa xmm0, xmm6
    paddd xmm0, [sha256_k + 48]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm6
    palignr xmm7, xmm5, 4
    paddd xmm3, xmm7
    sha256msg2 xmm3, xmm6
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm5, xmm6
    movdqa xmm0, xmm3
    paddd xmm0, [sha256_k + 64]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm3
    palignr xmm7, xmm6, 4
    paddd xmm4, xmm7
    sha256msg2 xmm4, xmm3
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm6, xmm3
    movdqa xmm0, xmm4
    paddd xmm0, [sha256_k + 80]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm4
    palignr xmm7, xmm3, 4
    paddd xmm5, xmm7
    sha256msg2 xmm5, xmm4
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm3, xmm4
    movdqa xmm0, xmm5
    paddd xmm0, [sha256_k + 96]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm5
    palignr xmm7, xmm4, 4
    paddd xmm6, xmm7
    sha256msg2 xmm6, xmm5
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm4, xmm5
    movdqa xmm0, xmm6
    paddd xmm0, [sha256_k + 112]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm6
    palignr xmm7, xmm5, 4
    paddd xmm3, xmm7
    sha256msg2 xmm3, xmm6
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm5, xmm6
    movdqa xmm0, xmm3
    paddd xmm0, [sha256_k + 128]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm3
    palignr xmm7, xmm6, 4
    paddd xmm4, xmm7
    sha256msg2 xmm4, xmm3
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm6, xmm3
    movdqa xmm0, xmm4
    paddd xmm0, [sha256_k + 144]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm4
    palignr xmm7, xmm3, 4
    paddd xmm5, xmm7
    sha256msg2 xmm5, xmm4
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm3, xmm4
    movdqa xmm0, xmm5
    paddd xmm0, [sha256_k + 160]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm5
    palignr xmm7, xmm4, 4
    paddd xmm6, xmm7
    sha256msg2 xmm6, xmm5
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm4, xmm5
    movdqa xmm0, xmm6
    paddd xmm0, [sha256_k + 176]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm6
    palignr xmm7, xmm5, 4
    paddd xmm3, xmm7
    sha256msg2 xmm3, xmm6
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm5, xmm6
    movdqa xmm0, xmm3
    paddd xmm0, [sha256_k + 192]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm3
    palignr xmm7, xmm6, 4
    paddd xmm4, xmm7
    sha256msg2 xmm4, xmm3
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    sha256msg1 xmm6, xmm3
    movdqa xmm0, xmm4
    paddd xmm0, [sha256_k + 208]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm4
    palignr xmm7, xmm3, 4
    paddd xmm5, xmm7
    sha256msg2 xmm5, xmm4
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    movdqa xmm0, xmm5
    paddd xmm0, [sha256_k + 224]
    sha256rnds2 xmm2, xmm1
    movdqa xmm7, xmm5
    palignr xmm7, xmm4, 4
    paddd xmm6, xmm7
    sha256msg2 xmm6, xmm5
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    movdqa xmm0, xmm6
    paddd xmm0, [sha256_k + 240]
    sha256rnds2 xmm2, xmm1
    pshufd xmm0, xmm0, 0x0E
    sha256rnds2 xmm1, xmm2
    paddd xmm1, xmm9
    paddd xmm2, xmm10
    pshufd xmm1, xmm1, 0x1B         ; FEBA
    pshufd xmm2, xmm2, 0xB1         ; DCHG
    movdqa xmm7, xmm1
    pblendw xmm1, xmm2, 0xF0        ; DCBA
    palignr xmm2, xmm7, 8           ; HGFE
    movdqu [rdi], xmm1
    movdqu [rdi + 16], xmm2
    ret

; sha256_compress - internal compression of one 64-byte block.
; in:  RDI = context (its state first), RSI = block; the context's caps
; select the SHA-extension kernel.
; clobbers: everything except callee-saved registers (which are preserved).
sha256_compress:
    test dword [rdi + SHA256_CTX_CAPS], CAP_SHA
    jnz sha256_compress_ni
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 272
    mov [rsp + 256], rdi
    mov rbx, rsp
    xor ecx, ecx
.load:
    mov eax, [rsi + rcx*4]
    bswap eax
    mov [rbx + rcx*4], eax
    inc ecx
    cmp ecx, 16
    jb .load
    mov ecx, 16
.expand:
    cmp ecx, 64
    jae .expanded
    mov eax, [rbx + rcx*4 - 60]
    mov edx, eax
    ror eax, 7
    ror edx, 18
    xor eax, edx
    mov edx, [rbx + rcx*4 - 60]
    shr edx, 3
    xor eax, edx
    add eax, [rbx + rcx*4 - 64]
    add eax, [rbx + rcx*4 - 28]
    mov edx, [rbx + rcx*4 - 8]
    mov esi, edx
    ror edx, 17
    ror esi, 19
    xor edx, esi
    mov esi, [rbx + rcx*4 - 8]
    shr esi, 10
    xor edx, esi
    add eax, edx
    mov [rbx + rcx*4], eax
    inc ecx
    jmp .expand
.expanded:
    mov rax, [rsp + 256]
    mov r8d, [rax + 0]
    mov r9d, [rax + 4]
    mov r10d, [rax + 8]
    mov r11d, [rax + 12]
    mov r12d, [rax + 16]
    mov r13d, [rax + 20]
    mov r14d, [rax + 24]
    mov r15d, [rax + 28]
    lea rbp, [sha256_k]
    xor ecx, ecx
.round:
    mov eax, r12d
    ror eax, 6
    mov edx, r12d
    ror edx, 11
    xor eax, edx
    mov edx, r12d
    ror edx, 25
    xor eax, edx
    mov edx, r12d
    and edx, r13d
    mov esi, r12d
    not esi
    and esi, r14d
    xor edx, esi
    add eax, edx
    add eax, [rbx + rcx*4]
    add eax, [rbp + rcx*4]
    add eax, r15d
    mov edx, r8d
    ror edx, 2
    mov esi, r8d
    ror esi, 13
    xor edx, esi
    mov esi, r8d
    ror esi, 22
    xor edx, esi
    mov esi, r8d
    or esi, r9d
    and esi, r10d
    mov edi, r8d
    and edi, r9d
    or esi, edi
    add edx, esi
    add r11d, eax
    mov r15d, r14d
    mov r14d, r13d
    mov r13d, r12d
    mov r12d, r11d
    mov r11d, r10d
    mov r10d, r9d
    mov r9d, r8d
    mov r8d, eax
    add r8d, edx
    inc ecx
    cmp ecx, 64
    jb .round
    mov rax, [rsp + 256]
    add [rax + 0], r8d
    add [rax + 4], r9d
    add [rax + 8], r10d
    add [rax + 12], r11d
    add [rax + 16], r12d
    add [rax + 20], r13d
    add [rax + 24], r14d
    add [rax + 28], r15d
    add rsp, 272
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; crypto_sha256_update - absorb bytes into a SHA-256 context.
; in:  RDI = context, RSI = data, RDX = length
; out: EAX = 0, or 1 on NULL context / NULL data with nonzero length
; clobbers: RAX, RCX, RDX, RSI, RDI, R8, R9.  RBX/R12-R15 preserved.
crypto_sha256_update:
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
    add [rbx + SHA256_CTX_LEN], rdx
.loop:
    test r13, r13
    jz .ok
    mov r14d, [rbx + SHA256_CTX_BUFLEN]
    mov ecx, 64
    sub ecx, r14d
    mov r8, r13
    cmp r8, rcx
    jbe .take
    mov r8, rcx
.take:
    lea rdi, [rbx + SHA256_CTX_BUF]
    add rdi, r14
    mov rsi, r12
    mov r15, r8
    mov rcx, r8
    rep movsb
    add r14, r15
    mov [rbx + SHA256_CTX_BUFLEN], r14d
    add r12, r15
    sub r13, r15
    cmp r14d, 64
    jne .loop
    mov rdi, rbx
    lea rsi, [rbx + SHA256_CTX_BUF]
    call sha256_compress
    mov dword [rbx + SHA256_CTX_BUFLEN], 0
    jmp .loop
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

; crypto_sha256_final - finish a SHA-256 context and write the digest.
; in:  RDI = context, RSI = output (32 bytes)
; out: EAX = 0, or 1 on NULL arguments
; clobbers: RAX, RCX, RDX, RSI, RDI.  RBX/R12/R13 preserved.
crypto_sha256_final:
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, [rbx + SHA256_CTX_LEN]
    mov ecx, [rbx + SHA256_CTX_BUFLEN]
    lea rdi, [rbx + SHA256_CTX_BUF]
    mov byte [rdi + rcx], 0x80
    inc ecx
    cmp ecx, 56
    jbe .pad
    mov edx, 64
    sub edx, ecx
    lea rdi, [rbx + SHA256_CTX_BUF]
    add rdi, rcx
    mov ecx, edx
    xor eax, eax
    rep stosb
    mov rdi, rbx
    lea rsi, [rbx + SHA256_CTX_BUF]
    call sha256_compress
    xor ecx, ecx
.pad:
    mov edx, 56
    sub edx, ecx
    lea rdi, [rbx + SHA256_CTX_BUF]
    add rdi, rcx
    mov ecx, edx
    xor eax, eax
    rep stosb
    mov rax, r13
    shl rax, 3
    bswap rax
    mov [rbx + SHA256_CTX_BUF + 56], rax
    mov rdi, rbx
    lea rsi, [rbx + SHA256_CTX_BUF]
    call sha256_compress
    xor ecx, ecx
.out:
    mov eax, [rbx + rcx*4]
    bswap eax
    mov [r12 + rcx*4], eax
    inc ecx
    cmp ecx, 8
    jb .out
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; crypto_sha256 - one-shot SHA-256.
; in:  RDI = data, RSI = length, RDX = output (32 bytes)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8, R9.  RBX/R12-R15 preserved.
crypto_sha256:
    push rbx
    push r12
    push r13
    sub rsp, SHA256_CTX_SIZE + 8
    test rdx, rdx
    jz .err
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov rdi, rsp
    mov esi, ecx
    call crypto_sha256_init
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r13
    call crypto_sha256_update
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r12
    call crypto_sha256_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, SHA256_CTX_SIZE + 8
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata' align 16
sha256_bswap: db 3,2,1,0, 7,6,5,4, 11,10,9,8, 15,14,13,12
sha256_k:
    dd 0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5
    dd 0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5
    dd 0xd807aa98,0x12835b01,0x243185be,0x550c7dc3
    dd 0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174
    dd 0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc
    dd 0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da
    dd 0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7
    dd 0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967
    dd 0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13
    dd 0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85
    dd 0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3
    dd 0xd192e819,0xd6990624,0xf40e3585,0x106aa070
    dd 0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5
    dd 0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3
    dd 0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208
    dd 0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2

section '.text' executable

