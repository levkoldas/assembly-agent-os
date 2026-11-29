; md5.asm - MD5 message digest, RFC 1321 (R. Rivest, April 1992).
;
; Algorithm: RFC 1321 section 3: the message is padded with 0x80, zeros and
; the 64-bit little-endian bit length (sections 3.1-3.2), then each 512-bit
; block runs the four 16-step rounds F, G, H, I of section 3.4 over the
; chaining words A..D initialised per section 3.3; the digest is A..D written
; little-endian (section 3.5).  The 64 additive constants are T[i] =
; floor(2^32 * |sin(i)|) as listed in section 3.4 (and md5c.c, appendix A.3).
;
; Representation: the 88-byte caller-owned context of md5.inc; the pending
; byte count is derived from the total length (len mod 64), so no separate
; counter can disagree with it.  Whole input blocks are compressed in place
; from the caller's buffer; only a partial head/tail is copied into the
; context block.
;
; Complexity: O(n) time for n input bytes (64 fixed steps per 64-byte block,
; one compression for padding, two when len mod 64 >= 56), O(1) space: the
; context plus at most 32 bytes of stack (md5 one-shot adds the 88-byte
; context on its stack frame).  The compression keeps A..D in R8D-R11D and
; reads message words directly (x86 is little-endian, matching RFC 1321
; section 2's byte-to-word convention).  Baseline x86-64 integer only.
;
; Failure behaviour: NULL context/output, or NULL data with a non-zero length,
; returns EAX = 1 without modifying the context; otherwise EAX = 0.
;
; Verification: tests/md5_test.c (RFC 1321 appendix A.5 suite, streaming vs
; one-shot over random splits for lengths 0..2000 and a multi-MiB input,
; against an independent C transcription of RFC 1321 section 3); FLAC
; STREAMINFO MD5 cross-checked with host `flac -t` in
; tests/codec_audio_roundtrip_test.c.

format ELF64
use64

include 'md5.inc'

section '.text' executable

public md5_init
public md5_update
public md5_final
public md5

; md5_init - load the RFC 1321 section 3.3 initial chaining words.
; in:  RDI = context (MD5_CTX_SIZE bytes)
; out: EAX = 0, or 1 if RDI is NULL
; clobbers: RAX
md5_init:
    test rdi, rdi
    jz .err
    mov dword [rdi + MD5_CTX_H + 0], 0x67452301
    mov dword [rdi + MD5_CTX_H + 4], 0xefcdab89
    mov dword [rdi + MD5_CTX_H + 8], 0x98badcfe
    mov dword [rdi + MD5_CTX_H + 12], 0x10325476
    mov qword [rdi + MD5_CTX_LEN], 0
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; One step of RFC 1321 section 3.4: a = b + ((a + fn(b,c,d) + X[k] + T) <<< s).
; The auxiliary functions use the equivalent forms
;   F(x,y,z) = z ^ (x & (y ^ z))     G(x,y,z) = y ^ (z & (x ^ y))
;   H(x,y,z) = x ^ y ^ z             I(x,y,z) = y ^ (x | ~z)
; EAX is the scratch register; RSI points at the 16 message words.
macro md5_ff a, b, c, d, k, s, t
{
    mov eax, c
    xor eax, d
    and eax, b
    xor eax, d
    add a, [rsi + k*4]
    add a, t
    add a, eax
    rol a, s
    add a, b
}

macro md5_gg a, b, c, d, k, s, t
{
    mov eax, b
    xor eax, c
    and eax, d
    xor eax, c
    add a, [rsi + k*4]
    add a, t
    add a, eax
    rol a, s
    add a, b
}

macro md5_hh a, b, c, d, k, s, t
{
    mov eax, b
    xor eax, c
    xor eax, d
    add a, [rsi + k*4]
    add a, t
    add a, eax
    rol a, s
    add a, b
}

macro md5_ii a, b, c, d, k, s, t
{
    mov eax, d
    not eax
    or eax, b
    xor eax, c
    add a, [rsi + k*4]
    add a, t
    add a, eax
    rol a, s
    add a, b
}

; md5_blocks - internal: compress RDX >= 1 consecutive 64-byte blocks.
; in:  RDI = chaining words (4 x u32), RSI = first block, RDX = block count
; clobbers: RAX, RDX, RSI, R8-R11 (RDI preserved).
md5_blocks:
    mov r8d, [rdi + 0]
    mov r9d, [rdi + 4]
    mov r10d, [rdi + 8]
    mov r11d, [rdi + 12]
.block:
    ; Round 1 (section 3.4, [abcd k s i] with F)
    md5_ff r8d, r9d, r10d, r11d,  0,  7, 0xd76aa478
    md5_ff r11d, r8d, r9d, r10d,  1, 12, 0xe8c7b756
    md5_ff r10d, r11d, r8d, r9d,  2, 17, 0x242070db
    md5_ff r9d, r10d, r11d, r8d,  3, 22, 0xc1bdceee
    md5_ff r8d, r9d, r10d, r11d,  4,  7, 0xf57c0faf
    md5_ff r11d, r8d, r9d, r10d,  5, 12, 0x4787c62a
    md5_ff r10d, r11d, r8d, r9d,  6, 17, 0xa8304613
    md5_ff r9d, r10d, r11d, r8d,  7, 22, 0xfd469501
    md5_ff r8d, r9d, r10d, r11d,  8,  7, 0x698098d8
    md5_ff r11d, r8d, r9d, r10d,  9, 12, 0x8b44f7af
    md5_ff r10d, r11d, r8d, r9d, 10, 17, 0xffff5bb1
    md5_ff r9d, r10d, r11d, r8d, 11, 22, 0x895cd7be
    md5_ff r8d, r9d, r10d, r11d, 12,  7, 0x6b901122
    md5_ff r11d, r8d, r9d, r10d, 13, 12, 0xfd987193
    md5_ff r10d, r11d, r8d, r9d, 14, 17, 0xa679438e
    md5_ff r9d, r10d, r11d, r8d, 15, 22, 0x49b40821
    ; Round 2 (G)
    md5_gg r8d, r9d, r10d, r11d,  1,  5, 0xf61e2562
    md5_gg r11d, r8d, r9d, r10d,  6,  9, 0xc040b340
    md5_gg r10d, r11d, r8d, r9d, 11, 14, 0x265e5a51
    md5_gg r9d, r10d, r11d, r8d,  0, 20, 0xe9b6c7aa
    md5_gg r8d, r9d, r10d, r11d,  5,  5, 0xd62f105d
    md5_gg r11d, r8d, r9d, r10d, 10,  9, 0x02441453
    md5_gg r10d, r11d, r8d, r9d, 15, 14, 0xd8a1e681
    md5_gg r9d, r10d, r11d, r8d,  4, 20, 0xe7d3fbc8
    md5_gg r8d, r9d, r10d, r11d,  9,  5, 0x21e1cde6
    md5_gg r11d, r8d, r9d, r10d, 14,  9, 0xc33707d6
    md5_gg r10d, r11d, r8d, r9d,  3, 14, 0xf4d50d87
    md5_gg r9d, r10d, r11d, r8d,  8, 20, 0x455a14ed
    md5_gg r8d, r9d, r10d, r11d, 13,  5, 0xa9e3e905
    md5_gg r11d, r8d, r9d, r10d,  2,  9, 0xfcefa3f8
    md5_gg r10d, r11d, r8d, r9d,  7, 14, 0x676f02d9
    md5_gg r9d, r10d, r11d, r8d, 12, 20, 0x8d2a4c8a
    ; Round 3 (H)
    md5_hh r8d, r9d, r10d, r11d,  5,  4, 0xfffa3942
    md5_hh r11d, r8d, r9d, r10d,  8, 11, 0x8771f681
    md5_hh r10d, r11d, r8d, r9d, 11, 16, 0x6d9d6122
    md5_hh r9d, r10d, r11d, r8d, 14, 23, 0xfde5380c
    md5_hh r8d, r9d, r10d, r11d,  1,  4, 0xa4beea44
    md5_hh r11d, r8d, r9d, r10d,  4, 11, 0x4bdecfa9
    md5_hh r10d, r11d, r8d, r9d,  7, 16, 0xf6bb4b60
    md5_hh r9d, r10d, r11d, r8d, 10, 23, 0xbebfbc70
    md5_hh r8d, r9d, r10d, r11d, 13,  4, 0x289b7ec6
    md5_hh r11d, r8d, r9d, r10d,  0, 11, 0xeaa127fa
    md5_hh r10d, r11d, r8d, r9d,  3, 16, 0xd4ef3085
    md5_hh r9d, r10d, r11d, r8d,  6, 23, 0x04881d05
    md5_hh r8d, r9d, r10d, r11d,  9,  4, 0xd9d4d039
    md5_hh r11d, r8d, r9d, r10d, 12, 11, 0xe6db99e5
    md5_hh r10d, r11d, r8d, r9d, 15, 16, 0x1fa27cf8
    md5_hh r9d, r10d, r11d, r8d,  2, 23, 0xc4ac5665
    ; Round 4 (I)
    md5_ii r8d, r9d, r10d, r11d,  0,  6, 0xf4292244
    md5_ii r11d, r8d, r9d, r10d,  7, 10, 0x432aff97
    md5_ii r10d, r11d, r8d, r9d, 14, 15, 0xab9423a7
    md5_ii r9d, r10d, r11d, r8d,  5, 21, 0xfc93a039
    md5_ii r8d, r9d, r10d, r11d, 12,  6, 0x655b59c3
    md5_ii r11d, r8d, r9d, r10d,  3, 10, 0x8f0ccc92
    md5_ii r10d, r11d, r8d, r9d, 10, 15, 0xffeff47d
    md5_ii r9d, r10d, r11d, r8d,  1, 21, 0x85845dd1
    md5_ii r8d, r9d, r10d, r11d,  8,  6, 0x6fa87e4f
    md5_ii r11d, r8d, r9d, r10d, 15, 10, 0xfe2ce6e0
    md5_ii r10d, r11d, r8d, r9d,  6, 15, 0xa3014314
    md5_ii r9d, r10d, r11d, r8d, 13, 21, 0x4e0811a1
    md5_ii r8d, r9d, r10d, r11d,  4,  6, 0xf7537e82
    md5_ii r11d, r8d, r9d, r10d, 11, 10, 0xbd3af235
    md5_ii r10d, r11d, r8d, r9d,  2, 15, 0x2ad7d2bb
    md5_ii r9d, r10d, r11d, r8d,  9, 21, 0xeb86d391
    ; A += AA, B += BB, C += CC, D += DD
    add r8d, [rdi + 0]
    add r9d, [rdi + 4]
    add r10d, [rdi + 8]
    add r11d, [rdi + 12]
    mov [rdi + 0], r8d
    mov [rdi + 4], r9d
    mov [rdi + 8], r10d
    mov [rdi + 12], r11d
    add rsi, 64
    dec rdx
    jnz .block
    ret

; md5_update - absorb bytes into an MD5 context.
; in:  RDI = context, RSI = data (may be NULL only when RDX = 0), RDX = length
; out: EAX = 0, or 1 on invalid arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8-R11.  RBX/R12-R14 preserved.
md5_update:
    push rbx
    push r12
    push r13
    push r14
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .ok
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, [rbx + MD5_CTX_LEN]
    add [rbx + MD5_CTX_LEN], rdx
    and r14d, 63                        ; pending bytes in the context block
    jz .whole
    ; fill the pending block
    mov ecx, 64
    sub ecx, r14d
    cmp rcx, r13
    jbe .fill
    mov rcx, r13
.fill:
    lea rdi, [rbx + MD5_CTX_BUF + r14]
    mov rsi, r12
    add r12, rcx
    sub r13, rcx
    add r14, rcx
    rep movsb
    cmp r14d, 64
    jne .ok
    mov rdi, rbx
    lea rsi, [rbx + MD5_CTX_BUF]
    mov edx, 1
    call md5_blocks
.whole:
    mov rdx, r13
    shr rdx, 6
    jz .tail
    mov rdi, rbx
    mov rsi, r12
    call md5_blocks
    mov r12, rsi                        ; md5_blocks advanced RSI past them
    and r13d, 63
.tail:
    mov rcx, r13
    lea rdi, [rbx + MD5_CTX_BUF]
    mov rsi, r12
    rep movsb
.ok:
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; md5_final - pad (RFC 1321 sections 3.1-3.2) and write the digest.
; in:  RDI = context, RSI = output (16 bytes)
; out: EAX = 0, or 1 on NULL arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8-R11.  RBX/R12/R13 preserved.
md5_final:
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, [rbx + MD5_CTX_LEN]
    mov ecx, r13d
    and ecx, 63
    mov byte [rbx + MD5_CTX_BUF + rcx], 0x80
    inc ecx
    cmp ecx, 56
    jbe .pad
    ; no room for the length: zero this block and compress it
    lea rdi, [rbx + MD5_CTX_BUF + rcx]
    neg ecx
    add ecx, 64
    xor eax, eax
    rep stosb
    mov rdi, rbx
    lea rsi, [rbx + MD5_CTX_BUF]
    mov edx, 1
    call md5_blocks
    xor ecx, ecx
.pad:
    lea rdi, [rbx + MD5_CTX_BUF + rcx]
    neg ecx
    add ecx, 56
    xor eax, eax
    rep stosb
    mov rax, r13
    shl rax, 3                          ; bit length mod 2^64, little-endian
    mov [rbx + MD5_CTX_BUF + 56], rax
    mov rdi, rbx
    lea rsi, [rbx + MD5_CTX_BUF]
    mov edx, 1
    call md5_blocks
    mov rax, [rbx + MD5_CTX_H + 0]
    mov rdx, [rbx + MD5_CTX_H + 8]
    mov [r12 + 0], rax
    mov [r12 + 8], rdx
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; md5 - one-shot MD5.
; in:  RDI = data (may be NULL only when RSI = 0), RSI = length,
;      RDX = output (16 bytes)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8-R11.  RBX/R12/R13 preserved.
md5:
    push rbx
    push r12
    push r13
    sub rsp, MD5_CTX_SIZE + 8
    test rdx, rdx
    jz .err
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov rdi, rsp
    call md5_init
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r13
    call md5_update
    test eax, eax
    jnz .ret
    mov rdi, rsp
    mov rsi, r12
    call md5_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, MD5_CTX_SIZE + 8
    pop r13
    pop r12
    pop rbx
    ret
