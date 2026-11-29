; sha512.asm - SHA-512 compression and streaming hash.
;
; Moved from crypto.asm so HMAC/HKDF and signature consumers share one
; implementation and constant table. Public entry points are in sha512.inc.

format ELF64
use64

include 'sha512.inc'

section '.text' executable

public crypto_sha512_init
public crypto_sha512_update
public crypto_sha512_final
public crypto_sha512

; ---------------------------------------------------------------- SHA-512 ---

; crypto_sha512_init - initialise a SHA-512 context.
; in:  RDI = context (208 bytes)
; out: EAX = 0, or 1 if RDI is NULL
; clobbers: RAX
crypto_sha512_init:
    test rdi, rdi
    jz .err
    mov rax, 0x6a09e667f3bcc908
    mov [rdi + 0], rax
    mov rax, 0xbb67ae8584caa73b
    mov [rdi + 8], rax
    mov rax, 0x3c6ef372fe94f82b
    mov [rdi + 16], rax
    mov rax, 0xa54ff53a5f1d36f1
    mov [rdi + 24], rax
    mov rax, 0x510e527fade682d1
    mov [rdi + 32], rax
    mov rax, 0x9b05688c2b3e6c1f
    mov [rdi + 40], rax
    mov rax, 0x1f83d9abfb41bd6b
    mov [rdi + 48], rax
    mov rax, 0x5be0cd19137e2179
    mov [rdi + 56], rax
    mov qword [rdi + SHA512_CTX_LEN], 0
    mov dword [rdi + SHA512_CTX_BUFLEN], 0
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; sha512_compress - internal compression of one 128-byte block.
; in:  RDI = state (8 x u64), RSI = block
sha512_compress:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 656
    mov [rsp + 640], rdi
    mov rbx, rsp
    xor ecx, ecx
.load:
    mov rax, [rsi + rcx*8]
    bswap rax
    mov [rbx + rcx*8], rax
    inc ecx
    cmp ecx, 16
    jb .load
    mov ecx, 16
.expand:
    cmp ecx, 80
    jae .expanded
    mov rax, [rbx + rcx*8 - 120]
    mov rdx, rax
    ror rax, 1
    ror rdx, 8
    xor rax, rdx
    mov rdx, [rbx + rcx*8 - 120]
    shr rdx, 7
    xor rax, rdx
    add rax, [rbx + rcx*8 - 128]
    add rax, [rbx + rcx*8 - 56]
    mov rdx, [rbx + rcx*8 - 16]
    mov rsi, rdx
    ror rdx, 19
    ror rsi, 61
    xor rdx, rsi
    mov rsi, [rbx + rcx*8 - 16]
    shr rsi, 6
    xor rdx, rsi
    add rax, rdx
    mov [rbx + rcx*8], rax
    inc ecx
    jmp .expand
.expanded:
    mov rax, [rsp + 640]
    mov r8, [rax + 0]
    mov r9, [rax + 8]
    mov r10, [rax + 16]
    mov r11, [rax + 24]
    mov r12, [rax + 32]
    mov r13, [rax + 40]
    mov r14, [rax + 48]
    mov r15, [rax + 56]
    lea rbp, [sha512_k]
    xor ecx, ecx
.round:
    mov rax, r12
    ror rax, 14
    mov rdx, r12
    ror rdx, 18
    xor rax, rdx
    mov rdx, r12
    ror rdx, 41
    xor rax, rdx
    mov rdx, r12
    and rdx, r13
    mov rsi, r12
    not rsi
    and rsi, r14
    xor rdx, rsi
    add rax, rdx
    add rax, [rbx + rcx*8]
    add rax, [rbp + rcx*8]
    add rax, r15
    mov rdx, r8
    ror rdx, 28
    mov rsi, r8
    ror rsi, 34
    xor rdx, rsi
    mov rsi, r8
    ror rsi, 39
    xor rdx, rsi
    mov rsi, r8
    or rsi, r9
    and rsi, r10
    mov rdi, r8
    and rdi, r9
    or rsi, rdi
    add rdx, rsi
    add r11, rax
    mov r15, r14
    mov r14, r13
    mov r13, r12
    mov r12, r11
    mov r11, r10
    mov r10, r9
    mov r9, r8
    mov r8, rax
    add r8, rdx
    inc ecx
    cmp ecx, 80
    jb .round
    mov rax, [rsp + 640]
    add [rax + 0], r8
    add [rax + 8], r9
    add [rax + 16], r10
    add [rax + 24], r11
    add [rax + 32], r12
    add [rax + 40], r13
    add [rax + 48], r14
    add [rax + 56], r15
    add rsp, 656
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; crypto_sha512_update - absorb bytes into a SHA-512 context.
; in:  RDI = context, RSI = data, RDX = length
; out: EAX = 0, or 1 on NULL context / NULL data with nonzero length
; clobbers: RAX, RCX, RDX, RSI, RDI, R8, R9.  RBX/R12-R15 preserved.
crypto_sha512_update:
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
    add [rbx + SHA512_CTX_LEN], rdx
.loop:
    test r13, r13
    jz .ok
    mov r14d, [rbx + SHA512_CTX_BUFLEN]
    mov ecx, 128
    sub ecx, r14d
    mov r8, r13
    cmp r8, rcx
    jbe .take
    mov r8, rcx
.take:
    lea rdi, [rbx + SHA512_CTX_BUF]
    add rdi, r14
    mov rsi, r12
    mov r15, r8
    mov rcx, r8
    rep movsb
    add r14, r15
    mov [rbx + SHA512_CTX_BUFLEN], r14d
    add r12, r15
    sub r13, r15
    cmp r14d, 128
    jne .loop
    mov rdi, rbx
    lea rsi, [rbx + SHA512_CTX_BUF]
    call sha512_compress
    mov dword [rbx + SHA512_CTX_BUFLEN], 0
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

; crypto_sha512_final - finish a SHA-512 context and write the digest.
; in:  RDI = context, RSI = output (64 bytes)
; out: EAX = 0, or 1 on NULL arguments
; clobbers: RAX, RCX, RDX, RSI, RDI.  RBX/R12/R13 preserved.
crypto_sha512_final:
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, [rbx + SHA512_CTX_LEN]
    mov ecx, [rbx + SHA512_CTX_BUFLEN]
    lea rdi, [rbx + SHA512_CTX_BUF]
    mov byte [rdi + rcx], 0x80
    inc ecx
    cmp ecx, 112
    jbe .pad
    mov edx, 128
    sub edx, ecx
    lea rdi, [rbx + SHA512_CTX_BUF]
    add rdi, rcx
    mov ecx, edx
    xor eax, eax
    rep stosb
    mov rdi, rbx
    lea rsi, [rbx + SHA512_CTX_BUF]
    call sha512_compress
    xor ecx, ecx
.pad:
    mov edx, 112
    sub edx, ecx
    lea rdi, [rbx + SHA512_CTX_BUF]
    add rdi, rcx
    mov ecx, edx
    xor eax, eax
    rep stosb
    mov rax, r13
    mov rdx, rax
    shr rdx, 61
    bswap rdx
    mov [rbx + SHA512_CTX_BUF + 112], rdx
    shl rax, 3
    bswap rax
    mov [rbx + SHA512_CTX_BUF + 120], rax
    mov rdi, rbx
    lea rsi, [rbx + SHA512_CTX_BUF]
    call sha512_compress
    xor ecx, ecx
.out:
    mov rax, [rbx + rcx*8]
    bswap rax
    mov [r12 + rcx*8], rax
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

; crypto_sha512 - one-shot SHA-512.
; in:  RDI = data, RSI = length, RDX = output (64 bytes)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8, R9.  RBX/R12/R13 preserved.
crypto_sha512:
    push rbx
    push r12
    push r13
    sub rsp, SHA512_CTX_SIZE + 8
    test rdx, rdx
    jz .err
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov rdi, rsp
    call crypto_sha512_init
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r13
    call crypto_sha512_update
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r12
    call crypto_sha512_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, SHA512_CTX_SIZE + 8
    pop r13
    pop r12
    pop rbx
    ret


section '.rodata' align 16
sha512_k:
    dq 0x428a2f98d728ae22,0x7137449123ef65cd,0xb5c0fbcfec4d3b2f,0xe9b5dba58189dbbc
    dq 0x3956c25bf348b538,0x59f111f1b605d019,0x923f82a4af194f9b,0xab1c5ed5da6d8118
    dq 0xd807aa98a3030242,0x12835b0145706fbe,0x243185be4ee4b28c,0x550c7dc3d5ffb4e2
    dq 0x72be5d74f27b896f,0x80deb1fe3b1696b1,0x9bdc06a725c71235,0xc19bf174cf692694
    dq 0xe49b69c19ef14ad2,0xefbe4786384f25e3,0x0fc19dc68b8cd5b5,0x240ca1cc77ac9c65
    dq 0x2de92c6f592b0275,0x4a7484aa6ea6e483,0x5cb0a9dcbd41fbd4,0x76f988da831153b5
    dq 0x983e5152ee66dfab,0xa831c66d2db43210,0xb00327c898fb213f,0xbf597fc7beef0ee4
    dq 0xc6e00bf33da88fc2,0xd5a79147930aa725,0x06ca6351e003826f,0x142929670a0e6e70
    dq 0x27b70a8546d22ffc,0x2e1b21385c26c926,0x4d2c6dfc5ac42aed,0x53380d139d95b3df
    dq 0x650a73548baf63de,0x766a0abb3c77b2a8,0x81c2c92e47edaee6,0x92722c851482353b
    dq 0xa2bfe8a14cf10364,0xa81a664bbc423001,0xc24b8b70d0f89791,0xc76c51a30654be30
    dq 0xd192e819d6ef5218,0xd69906245565a910,0xf40e35855771202a,0x106aa07032bbd1b8
    dq 0x19a4c116b8d2d0c8,0x1e376c085141ab53,0x2748774cdf8eeb99,0x34b0bcb5e19b48a8
    dq 0x391c0cb3c5c95a63,0x4ed8aa4ae3418acb,0x5b9cca4f7763e373,0x682e6ff3d6b2b8a3
    dq 0x748f82ee5defb2fc,0x78a5636f43172f60,0x84c87814a1f0ab72,0x8cc702081a6439ec
    dq 0x90befffa23631e28,0xa4506cebde82bde9,0xbef9a3f7b2c67915,0xc67178f2e372532b
    dq 0xca273eceea26619c,0xd186b8c721c0c207,0xeada7dd6cde0eb1e,0xf57d4f7fee6ed178
    dq 0x06f067aa72176fba,0x0a637dc5a2c898a6,0x113f9804bef90dae,0x1b710b35131c471b
    dq 0x28db77f523047d84,0x32caab7b40c72493,0x3c9ebe0a15c9bebc,0x431d67c49c100d4c
    dq 0x4cc5d4becb3e42b6,0x597f299cfc657e2a,0x5fcb6fab3ad6faec,0x6c44198c4a475817

