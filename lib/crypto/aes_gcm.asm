; aes_gcm.asm - AES (FIPS-197) block, CBC and CTR modes (SP 800-38A) and
; AES-GCM (SP 800-38D) over caller-owned expanded keys.
;
; Public entry points and layouts are in aes_gcm.inc.
;
; Kernel selection.  crypto_aes_expand_key runs the module's only CPUID and
; records AESK_IMPL / AESK_CLMUL in the key context; every operation branches
; on that record once per call, never per block.  The table kernels remain
; because a library may not assume CPU features it has not checked.
;
; AES-NI CTR.  Eight independent counter blocks per iteration keep the
; AESENC pipeline full (AESENC latency ~4 cycles, throughput 1-2/cycle on
; current cores), the schedule of Gueron, "Intel Advanced Encryption Standard
; (AES) New Instructions Set", rev. 3.01 (Intel, 2012), parallel CTR, as
; used by OpenSSL aesni_ctr32_encrypt_blocks.  The counter is held
; byte-reflected so inc32 is one PADDD on dword 0 (it wraps modulo 2^32
; exactly as SP 800-38D 6.2 requires) and one PSHUFB restores block order.
; Remainders take a 1-block loop and a zero-padded partial block.
;
; GHASH.  PCLMULQDQ with Karatsuba (3 multiplies per 128x128 product) and
; the two-phase shift/XOR reduction modulo x^128 + x^7 + x^2 + x + 1 in the
; bit-reflected domain: Gueron and Kounavis, "Intel Carry-Less Multiplication
; Instruction and its Usage for Computing the GCM Mode" (Intel, 2010;
; rev. 2.02, 2014).  The hash key is stored twisted as rev(H * x^-1) ("H<<1
; mod P", as OpenSSL gcm_init_clmul and Linux ghash-clmulni-intel do), so a
; reflected product of rev(A) and rev(B * x^-1) reduces straight to
; rev(A * B) without the per-product 1-bit shift.  Four blocks share one
; reduction (aggregated reduction, ibid.):
;   Y' = (Y ^ X1) H^4 ^ X2 H^3 ^ X3 H^2 ^ X4 H,
; with H^1..H^4 and their Karatsuba half-sums precomputed at key setup.
; Cost per block: 3 PCLMULQDQ plus a quarter reduction.  Rejected: Shoup
; 4-bit tables (secret-indexed loads leak through the cache) and per-block
; reduction (4x the reduction work).  gf128_mul (bit-serial, 128 fixed
; iterations, constant time) is the non-CLMUL kernel.
;
; Encryption and hashing are two passes over the record (CTR, then GHASH of
; the ciphertext) rather than one stitched loop: a TLS record (<= 16 KiB)
; stays in L1/L2 between the passes.  Measured throughput is reported by
; tests/aes_gcm_bench.c.

format ELF64
use64

include 'aes_gcm.inc'
include 'constant_time.inc'

extrn crypto_ct_memcmp

section '.text' executable

public crypto_aes_expand_key
public crypto_aes_encrypt_block
public crypto_aes_decrypt_block
public crypto_aes_cbc_encrypt
public crypto_aes_cbc_decrypt
public crypto_aes_ctr
public crypto_aes_gcm_init
public crypto_aes_gcm_seal
public crypto_aes_gcm_open

; ------------------------------------------------------------------- AES ---

; Substitute every byte of a 32-bit big-endian word through the S-box.
; Clobbers ECX and EDX; leaves the result in the given register.
macro AES_SUBWORD reg {
    mov edx, reg
    and edx, 0xff
    movzx edx, byte [aes_sbox + rdx]
    mov ecx, edx
    mov edx, reg
    shr edx, 8
    and edx, 0xff
    movzx edx, byte [aes_sbox + rdx]
    shl edx, 8
    or ecx, edx
    mov edx, reg
    shr edx, 16
    and edx, 0xff
    movzx edx, byte [aes_sbox + rdx]
    shl edx, 16
    or ecx, edx
    mov edx, reg
    shr edx, 24
    movzx edx, byte [aes_sbox + rdx]
    shl edx, 24
    or ecx, edx
    mov reg, ecx
}

; Branch-free multiply by x in GF(2^8).
macro XTIME32 reg, tmp {
    mov tmp, reg
    shr tmp, 7
    neg tmp
    and tmp, 0x1b
    shl reg, 1
    xor reg, tmp
    and reg, 0xff
}

macro AES_SUBBYTES base {
    movzx eax, byte [base+0]
    movzx eax, byte [aes_sbox+rax]
    mov [base+0], al
    movzx eax, byte [base+1]
    movzx eax, byte [aes_sbox+rax]
    mov [base+1], al
    movzx eax, byte [base+2]
    movzx eax, byte [aes_sbox+rax]
    mov [base+2], al
    movzx eax, byte [base+3]
    movzx eax, byte [aes_sbox+rax]
    mov [base+3], al
    movzx eax, byte [base+4]
    movzx eax, byte [aes_sbox+rax]
    mov [base+4], al
    movzx eax, byte [base+5]
    movzx eax, byte [aes_sbox+rax]
    mov [base+5], al
    movzx eax, byte [base+6]
    movzx eax, byte [aes_sbox+rax]
    mov [base+6], al
    movzx eax, byte [base+7]
    movzx eax, byte [aes_sbox+rax]
    mov [base+7], al
    movzx eax, byte [base+8]
    movzx eax, byte [aes_sbox+rax]
    mov [base+8], al
    movzx eax, byte [base+9]
    movzx eax, byte [aes_sbox+rax]
    mov [base+9], al
    movzx eax, byte [base+10]
    movzx eax, byte [aes_sbox+rax]
    mov [base+10], al
    movzx eax, byte [base+11]
    movzx eax, byte [aes_sbox+rax]
    mov [base+11], al
    movzx eax, byte [base+12]
    movzx eax, byte [aes_sbox+rax]
    mov [base+12], al
    movzx eax, byte [base+13]
    movzx eax, byte [aes_sbox+rax]
    mov [base+13], al
    movzx eax, byte [base+14]
    movzx eax, byte [aes_sbox+rax]
    mov [base+14], al
    movzx eax, byte [base+15]
    movzx eax, byte [aes_sbox+rax]
    mov [base+15], al
}

macro AES_INVSUBBYTES base {
    movzx eax, byte [base+0]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+0], al
    movzx eax, byte [base+1]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+1], al
    movzx eax, byte [base+2]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+2], al
    movzx eax, byte [base+3]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+3], al
    movzx eax, byte [base+4]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+4], al
    movzx eax, byte [base+5]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+5], al
    movzx eax, byte [base+6]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+6], al
    movzx eax, byte [base+7]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+7], al
    movzx eax, byte [base+8]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+8], al
    movzx eax, byte [base+9]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+9], al
    movzx eax, byte [base+10]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+10], al
    movzx eax, byte [base+11]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+11], al
    movzx eax, byte [base+12]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+12], al
    movzx eax, byte [base+13]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+13], al
    movzx eax, byte [base+14]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+14], al
    movzx eax, byte [base+15]
    movzx eax, byte [aes_inv_sbox+rax]
    mov [base+15], al
}

macro AES_SHIFTROWS base {
    mov al, [base+1]
    mov dl, [base+5]
    mov [base+1], dl
    mov dl, [base+9]
    mov [base+5], dl
    mov dl, [base+13]
    mov [base+9], dl
    mov [base+13], al
    mov al, [base+2]
    mov dl, [base+10]
    mov [base+2], dl
    mov [base+10], al
    mov al, [base+6]
    mov dl, [base+14]
    mov [base+6], dl
    mov [base+14], al
    mov al, [base+15]
    mov dl, [base+11]
    mov [base+15], dl
    mov dl, [base+7]
    mov [base+11], dl
    mov dl, [base+3]
    mov [base+7], dl
    mov [base+3], al
}

macro AES_INVSHIFTROWS base {
    mov al, [base+13]
    mov dl, [base+9]
    mov [base+13], dl
    mov dl, [base+5]
    mov [base+9], dl
    mov dl, [base+1]
    mov [base+5], dl
    mov [base+1], al
    mov al, [base+2]
    mov dl, [base+10]
    mov [base+2], dl
    mov [base+10], al
    mov al, [base+6]
    mov dl, [base+14]
    mov [base+6], dl
    mov [base+14], al
    mov al, [base+7]
    mov dl, [base+11]
    mov [base+7], dl
    mov dl, [base+15]
    mov [base+11], dl
    mov dl, [base+3]
    mov [base+15], dl
    mov [base+3], al
}

macro AES_MIXCOL base, off {
    movzx r8d, byte [base+off+0]
    movzx r9d, byte [base+off+1]
    movzx r10d, byte [base+off+2]
    movzx r11d, byte [base+off+3]
    mov eax, r8d
    XTIME32 eax, ecx
    mov edx, r9d
    XTIME32 edx, ecx
    mov esi, r10d
    XTIME32 esi, ecx
    mov edi, r11d
    XTIME32 edi, ecx
    mov ecx, eax
    xor ecx, edx
    xor ecx, r9d
    xor ecx, r10d
    xor ecx, r11d
    mov [base+off+0], cl
    mov ecx, r8d
    xor ecx, edx
    xor ecx, esi
    xor ecx, r10d
    xor ecx, r11d
    mov [base+off+1], cl
    mov ecx, r8d
    xor ecx, r9d
    xor ecx, esi
    xor ecx, edi
    xor ecx, r11d
    mov [base+off+2], cl
    mov ecx, eax
    xor ecx, r8d
    xor ecx, r9d
    xor ecx, r10d
    xor ecx, edi
    mov [base+off+3], cl
}

macro AES_INVMIXCOL base, off {
    movzx eax, byte [base+off+0]
    movzx eax, byte [aes_t14+rax]
    movzx edx, byte [base+off+1]
    movzx edx, byte [aes_t11+rdx]
    xor eax, edx
    movzx edx, byte [base+off+2]
    movzx edx, byte [aes_t13+rdx]
    xor eax, edx
    movzx edx, byte [base+off+3]
    movzx edx, byte [aes_t9+rdx]
    xor eax, edx
    mov r8d, eax
    movzx eax, byte [base+off+0]
    movzx eax, byte [aes_t9+rax]
    movzx edx, byte [base+off+1]
    movzx edx, byte [aes_t14+rdx]
    xor eax, edx
    movzx edx, byte [base+off+2]
    movzx edx, byte [aes_t11+rdx]
    xor eax, edx
    movzx edx, byte [base+off+3]
    movzx edx, byte [aes_t13+rdx]
    xor eax, edx
    mov r9d, eax
    movzx eax, byte [base+off+0]
    movzx eax, byte [aes_t13+rax]
    movzx edx, byte [base+off+1]
    movzx edx, byte [aes_t9+rdx]
    xor eax, edx
    movzx edx, byte [base+off+2]
    movzx edx, byte [aes_t14+rdx]
    xor eax, edx
    movzx edx, byte [base+off+3]
    movzx edx, byte [aes_t11+rdx]
    xor eax, edx
    mov r10d, eax
    movzx eax, byte [base+off+0]
    movzx eax, byte [aes_t11+rax]
    movzx edx, byte [base+off+1]
    movzx edx, byte [aes_t13+rdx]
    xor eax, edx
    movzx edx, byte [base+off+2]
    movzx edx, byte [aes_t9+rdx]
    xor eax, edx
    movzx edx, byte [base+off+3]
    movzx edx, byte [aes_t14+rdx]
    xor eax, edx
    mov r11d, eax
    mov [base+off+0], r8b
    mov [base+off+1], r9b
    mov [base+off+2], r10b
    mov [base+off+3], r11b
}

; aes_expand_key_core - FIPS-197 section 5.2 key expansion.
; in:  RDI = key, ESI = 128, 192 or 256, RDX = AESK
; out: EAX = 0 (round keys and AESK_ROUNDS written), or 1 on invalid arguments
aes_expand_key_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .err
    cmp esi, 128
    je .okbits
    cmp esi, 192
    je .okbits
    cmp esi, 256
    jne .err
.okbits:
    mov rbx, rdx
    mov r12d, esi
    shr r12d, 5
    mov r13d, r12d
    add r13d, 6
    mov [rbx + AESK_ROUNDS], r13d
    mov r14d, r13d
    inc r14d
    shl r14d, 2
    xor ecx, ecx
.copy:
    mov eax, [rdi + rcx*4]
    mov [rbx + rcx*4], eax
    inc ecx
    cmp ecx, r12d
    jb .copy
    mov r15d, r12d
.loop:
    cmp r15d, r14d
    jae .done
    mov eax, r15d
    xor edx, edx
    div r12d
    mov r10d, eax
    mov r11d, edx
    mov eax, [rbx + r15*4 - 4]
    bswap eax
    test r11d, r11d
    jnz .maybe_sub
    rol eax, 8
    AES_SUBWORD eax
    movzx edx, byte [aes_rcon + r10]
    shl edx, 24
    xor eax, edx
    jmp .xorw
.maybe_sub:
    cmp r12d, 8
    jne .xorw
    cmp r11d, 4
    jne .xorw
    AES_SUBWORD eax
.xorw:
    mov ecx, r15d
    sub ecx, r12d
    mov edx, [rbx + rcx*4]
    bswap edx
    xor eax, edx
    bswap eax
    mov [rbx + r15*4], eax
    inc r15d
    jmp .loop
.done:
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; aes_encrypt_core - internal scalar AES block encryption.
; in:  RDI = round keys, ESI = rounds (10 or 14), RDX = input, RCX = output
aes_encrypt_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov rbp, rsp
    mov rbx, rdi
    mov r12d, esi
    mov r13, rcx
    mov rax, [rdx]
    mov [rbp], rax
    mov rax, [rdx+8]
    mov [rbp+8], rax
    mov rax, [rbx]
    xor [rbp], rax
    mov rax, [rbx+8]
    xor [rbp+8], rax
    mov r14d, 1
.mid:
    cmp r14d, r12d
    jae .last
    AES_SUBBYTES rbp
    AES_SHIFTROWS rbp
    AES_MIXCOL rbp, 0
    AES_MIXCOL rbp, 4
    AES_MIXCOL rbp, 8
    AES_MIXCOL rbp, 12
    mov eax, r14d
    shl eax, 4
    mov r15d, eax
    mov rax, [rbx + r15]
    xor [rbp], rax
    mov rax, [rbx + r15 + 8]
    xor [rbp+8], rax
    inc r14d
    jmp .mid
.last:
    AES_SUBBYTES rbp
    AES_SHIFTROWS rbp
    mov eax, r12d
    shl eax, 4
    mov r15d, eax
    mov rax, [rbx + r15]
    xor [rbp], rax
    mov rax, [rbx + r15 + 8]
    xor [rbp+8], rax
    mov rax, [rbp]
    mov [r13], rax
    mov rax, [rbp+8]
    mov [r13+8], rax
    xor eax, eax
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; aes_decrypt_core - internal scalar AES block decryption.
; in:  RDI = round keys, ESI = rounds (10 or 14), RDX = input, RCX = output
aes_decrypt_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov rbp, rsp
    mov rbx, rdi
    mov r12d, esi
    mov r13, rcx
    mov rax, [rdx]
    mov [rbp], rax
    mov rax, [rdx+8]
    mov [rbp+8], rax
    mov eax, r12d
    shl eax, 4
    mov r15d, eax
    mov rax, [rbx + r15]
    xor [rbp], rax
    mov rax, [rbx + r15 + 8]
    xor [rbp+8], rax
    mov r14d, r12d
    dec r14d
.mid:
    cmp r14d, 1
    jb .last
    AES_INVSHIFTROWS rbp
    AES_INVSUBBYTES rbp
    mov eax, r14d
    shl eax, 4
    mov r15d, eax
    mov rax, [rbx + r15]
    xor [rbp], rax
    mov rax, [rbx + r15 + 8]
    xor [rbp+8], rax
    AES_INVMIXCOL rbp, 0
    AES_INVMIXCOL rbp, 4
    AES_INVMIXCOL rbp, 8
    AES_INVMIXCOL rbp, 12
    dec r14d
    jmp .mid
.last:
    AES_INVSHIFTROWS rbp
    AES_INVSUBBYTES rbp
    mov rax, [rbx]
    xor [rbp], rax
    mov rax, [rbx+8]
    xor [rbp+8], rax
    mov rax, [rbp]
    mov [r13], rax
    mov rax, [rbp+8]
    mov [r13+8], rax
    xor eax, eax
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------- AES-NI kernels ---

; The AES-NI macros take RDI = AESK and EAX = rounds (10, 12 or 14) and use
; XMM8 for the round key and R9 as scratch.  Round keys are loaded with
; MOVDQU, so contexts need no alignment.
macro AESNI_ROUND off, [reg] {
common
    movdqu xmm8, [rdi + off]
forward
    aesenc reg, xmm8
}

; Encrypt every listed register in place.
macro AESNI_CIPHER [reg] {
common
    local .last
    movdqu xmm8, [rdi]
forward
    pxor reg, xmm8
common
    AESNI_ROUND 16, reg
    AESNI_ROUND 32, reg
    AESNI_ROUND 48, reg
    AESNI_ROUND 64, reg
    AESNI_ROUND 80, reg
    AESNI_ROUND 96, reg
    AESNI_ROUND 112, reg
    AESNI_ROUND 128, reg
    AESNI_ROUND 144, reg
    cmp eax, 10
    je .last
    AESNI_ROUND 160, reg
    AESNI_ROUND 176, reg
    cmp eax, 12
    je .last
    AESNI_ROUND 192, reg
    AESNI_ROUND 208, reg
.last:
    mov r9d, eax
    shl r9d, 4
    movdqu xmm8, [rdi + r9]
forward
    aesenclast reg, xmm8
}

; Next counter block into reg; XMM14 = reflected counter, XMM13 = 1 in
; dword 0, XMM15 = byte-reversal mask.
macro CTR_NEXT reg {
    movdqa reg, xmm14
    pshufb reg, xmm15
    paddd xmm14, xmm13
}

; XOR block reg with source block i and store destination block i
; (RDX = source, RCX = destination).
macro CTR_XOR_STORE reg, i {
    movdqu xmm9, [rdx + 16*i]
    pxor reg, xmm9
    movdqu [rcx + 16*i], reg
}

; ----------------------------------------------------- kernel selection ---

; aes_detect - the module's only CPUID: choose the AES and GHASH kernels.
; out: EAX = AESK_IMPL (AES-NI and SSSE3), EDX = AESK_CLMUL (PCLMULQDQ and
;      SSSE3).  clobbers: RCX.
aes_detect:
    push rbx
    mov eax, 1
    xor ecx, ecx
    cpuid
    mov eax, ecx
    shr eax, 25                     ; CPUID.1:ECX.AESNI
    mov edx, ecx
    shr edx, 9                      ; CPUID.1:ECX.SSSE3 (PSHUFB)
    and eax, edx
    and eax, 1
    shr ecx, 1                      ; CPUID.1:ECX.PCLMULQDQ
    and edx, ecx
    and edx, 1
    pop rbx
    ret

; crypto_aes_expand_key - expand a key and record the kernel selection.
; in:  RDI = key (16, 24 or 32 bytes), ESI = 128, 192 or 256, RDX = AESK
; out: EAX = 0, or 1 on invalid arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8-R11.
crypto_aes_expand_key:
    push rbx
    mov rbx, rdx
    call aes_expand_key_core
    test eax, eax
    jnz .ret
    call aes_detect
    mov [rbx + AESK_IMPL], eax
    mov [rbx + AESK_CLMUL], edx
    xor eax, eax
.ret:
    pop rbx
    ret

; ------------------------------------------------------------ AES block ---

; crypto_aes_encrypt_block - encrypt one block.
; in:  RDI = AESK, RSI = input (16), RDX = output (16); may alias
; out: EAX = 0.  clobbers: caller-saved registers, XMM0/XMM8 (AES-NI).
crypto_aes_encrypt_block:
    cmp dword [rdi + AESK_IMPL], 0
    je .table
    mov eax, [rdi + AESK_ROUNDS]
    movdqu xmm0, [rsi]
    AESNI_CIPHER xmm0
    movdqu [rdx], xmm0
    xor eax, eax
    ret
.table:
    mov rcx, rdx
    mov rdx, rsi
    mov esi, [rdi + AESK_ROUNDS]
    jmp aes_encrypt_core

; crypto_aes_decrypt_block - decrypt one block (table inverse cipher; the
; forward schedule is used directly, so AESK needs no inverse schedule).
; in:  RDI = AESK, RSI = input (16), RDX = output (16); may alias
; out: EAX = 0.  clobbers: caller-saved registers.
crypto_aes_decrypt_block:
    mov rcx, rdx
    mov rdx, rsi
    mov esi, [rdi + AESK_ROUNDS]
    jmp aes_decrypt_core

; ------------------------------------------------------------------ CBC ---

; aes_cbc_core - CBC mode (SP 800-38A 6.2).
; in:  RDI = AESK, RSI = IV (16), RDX = input, RCX = length (multiple of 16),
;      R8 = output, R10D = 1 for decrypt
; out: EAX = 0, or 1 on invalid arguments
aes_cbc_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rcx, rcx
    jz .ok
    test cl, 15
    jnz .err
    test rdx, rdx
    jz .err
    test r8, r8
    jz .err
    mov rbx, rdi
    mov r12, rdx
    mov r13, r8
    mov r14, rcx
    mov rax, [rsi]
    mov [rsp], rax
    mov rax, [rsi + 8]
    mov [rsp + 8], rax
    test r10d, r10d
    jnz .dloop
    cmp dword [rbx + AESK_IMPL], 0
    je .eloop
    mov eax, [rbx + AESK_ROUNDS]
    movdqu xmm0, [rsp]
.niloop:
    movdqu xmm1, [r12]
    pxor xmm0, xmm1
    AESNI_CIPHER xmm0
    movdqu [r13], xmm0
    add r12, 16
    add r13, 16
    sub r14, 16
    jnz .niloop
    jmp .ok
.eloop:
    mov rax, [r12]
    xor rax, [rsp]
    mov [rsp + 16], rax
    mov rax, [r12 + 8]
    xor rax, [rsp + 8]
    mov [rsp + 24], rax
    mov rdi, rbx
    mov esi, [rbx + AESK_ROUNDS]
    lea rdx, [rsp + 16]
    mov rcx, rsp
    call aes_encrypt_core
    mov rax, [rsp]
    mov [r13], rax
    mov rax, [rsp + 8]
    mov [r13 + 8], rax
    add r12, 16
    add r13, 16
    sub r14, 16
    jnz .eloop
    jmp .ok
.dloop:
    ; keep the ciphertext block: IN and OUT may alias
    mov rax, [r12]
    mov [rsp + 16], rax
    mov rax, [r12 + 8]
    mov [rsp + 24], rax
    mov rdi, rbx
    mov esi, [rbx + AESK_ROUNDS]
    lea rdx, [rsp + 16]
    mov rcx, r13
    call aes_decrypt_core
    mov rax, [rsp]
    xor [r13], rax
    mov rax, [rsp + 8]
    xor [r13 + 8], rax
    mov rax, [rsp + 16]
    mov [rsp], rax
    mov rax, [rsp + 24]
    mov [rsp + 8], rax
    add r12, 16
    add r13, 16
    sub r14, 16
    jnz .dloop
.ok:
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; crypto_aes_cbc_encrypt - AES-CBC encryption.
; in:  RDI = AESK, RSI = IV (16), RDX = input, RCX = length (multiple of 16),
;      R8 = output.  IN and OUT may alias exactly.
; out: EAX = 0, or 1 on invalid arguments
; clobbers: caller-saved registers, XMM0/XMM1/XMM8 (AES-NI).
crypto_aes_cbc_encrypt:
    xor r10d, r10d
    jmp aes_cbc_core

; crypto_aes_cbc_decrypt - AES-CBC decryption, same arguments and results.
crypto_aes_cbc_decrypt:
    mov r10d, 1
    jmp aes_cbc_core

; ------------------------------------------------------------------ CTR ---

; aes_ctr32 - XOR whole blocks with the keystream of a 32-bit counter
; (SP 800-38D inc32: the last four bytes count big-endian and wrap).
; in:  RDI = AESK, RSI = counter block (16; left holding the next counter),
;      RDX = source, RCX = destination (may alias the source exactly),
;      R8 = block count
; clobbers: caller-saved registers, XMM0-XMM15 (AES-NI).
aes_ctr32:
    test r8, r8
    jz .ret
    cmp dword [rdi + AESK_IMPL], 0
    je aes_tbl_ctr32
    movdqa xmm15, [aes_bswap_mask]
    movdqu xmm14, [rsi]
    pshufb xmm14, xmm15
    movdqa xmm13, [aes_ctr_one]
    mov eax, [rdi + AESK_ROUNDS]
.eight:
    cmp r8, 8
    jb .one
    CTR_NEXT xmm0
    CTR_NEXT xmm1
    CTR_NEXT xmm2
    CTR_NEXT xmm3
    CTR_NEXT xmm4
    CTR_NEXT xmm5
    CTR_NEXT xmm6
    CTR_NEXT xmm7
    AESNI_CIPHER xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7
    CTR_XOR_STORE xmm0, 0
    CTR_XOR_STORE xmm1, 1
    CTR_XOR_STORE xmm2, 2
    CTR_XOR_STORE xmm3, 3
    CTR_XOR_STORE xmm4, 4
    CTR_XOR_STORE xmm5, 5
    CTR_XOR_STORE xmm6, 6
    CTR_XOR_STORE xmm7, 7
    add rdx, 128
    add rcx, 128
    sub r8, 8
    jmp .eight
.one:
    test r8, r8
    jz .done
    CTR_NEXT xmm0
    AESNI_CIPHER xmm0
    CTR_XOR_STORE xmm0, 0
    add rdx, 16
    add rcx, 16
    dec r8
    jmp .one
.done:
    pshufb xmm14, xmm15
    movdqu [rsi], xmm14
.ret:
    ret

; aes_tbl_ctr32 - table-kernel body of aes_ctr32 (same arguments, R8 > 0).
aes_tbl_ctr32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, 16
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
.loop:
    mov rdi, rbx
    mov esi, [rbx + AESK_ROUNDS]
    mov rdx, rbp
    mov rcx, rsp
    call aes_encrypt_core
    mov rax, [r12]
    xor rax, [rsp]
    mov [r13], rax
    mov rax, [r12 + 8]
    xor rax, [rsp + 8]
    mov [r13 + 8], rax
    mov eax, [rbp + 12]
    bswap eax
    inc eax
    bswap eax
    mov [rbp + 12], eax
    add r12, 16
    add r13, 16
    dec r14
    jnz .loop
    xor eax, eax
    mov [rsp], rax
    mov [rsp + 8], rax
    add rsp, 16
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; crypto_aes_ctr - AES-CTR (SP 800-38A 6.5) with a 128-bit big-endian counter.
; in:  RDI = AESK, RSI = initial counter block (16, not modified),
;      RDX = input, RCX = length, R8 = output (may alias the input exactly)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: caller-saved registers, XMM0-XMM15 (AES-NI).
; The 32-bit counter kernel runs in spans that end where the low word wraps;
; the carry into the upper 96 bits is applied between spans.
crypto_aes_ctr:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    test rcx, rcx
    jz .ok
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    test r8, r8
    jz .err
    mov rbx, rdi
    mov r12, rdx
    mov r13, r8
    mov r14, rcx
    mov rax, [rsi]
    mov [rsp], rax
    mov rax, [rsi + 8]
    mov [rsp + 8], rax
    mov r15, r14
    shr r15, 4
.span:
    test r15, r15
    jz .tail
    mov eax, [rsp + 12]
    bswap eax
    mov rbp, 0x100000000
    sub rbp, rax                    ; blocks until the low word wraps
    cmp rbp, r15
    jbe .take
    mov rbp, r15
.take:
    mov rdi, rbx
    mov rsi, rsp
    mov rdx, r12
    mov rcx, r13
    mov r8, rbp
    call aes_ctr32
    mov rax, rbp
    shl rax, 4
    add r12, rax
    add r13, rax
    sub r15, rbp
    cmp dword [rsp + 12], 0
    jne .span
    mov ecx, 11
.carry:
    inc byte [rsp + rcx]
    jnz .span
    dec ecx
    jns .carry
    jmp .span
.tail:
    mov r15, r14
    and r15d, 15
    jz .ok
    xor eax, eax
    mov [rsp + 16], rax
    mov [rsp + 24], rax
    lea rdi, [rsp + 16]
    mov rsi, r12
    mov rcx, r15
    rep movsb
    mov rdi, rbx
    mov rsi, rsp
    lea rdx, [rsp + 16]
    lea rcx, [rsp + 16]
    mov r8d, 1
    call aes_ctr32
    mov rdi, r13
    lea rsi, [rsp + 16]
    mov rcx, r15
    rep movsb
.ok:
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------- GHASH ---

; Karatsuba product of reflected block a with HTAB entry k (RDI = GCMK):
; GH_MUL_FIRST starts the accumulators XMM5 (low), XMM6 (high) and XMM7
; (middle, before the low/high correction); GH_MUL_ACC adds to them.
macro GH_MUL_FIRST a, k {
    movdqu xmm8, [rdi + GCMK_HTAB + 16*k]
    movdqa xmm5, a
    pclmulqdq xmm5, xmm8, 0x00
    movdqa xmm6, a
    pclmulqdq xmm6, xmm8, 0x11
    pshufd xmm7, a, 0x4e
    pxor xmm7, a
    movq xmm9, qword [rdi + GCMK_HKAR + 8*k]
    pclmulqdq xmm7, xmm9, 0x00
}

macro GH_MUL_ACC a, k {
    movdqu xmm8, [rdi + GCMK_HTAB + 16*k]
    movdqa xmm10, a
    pclmulqdq xmm10, xmm8, 0x00
    pxor xmm5, xmm10
    movdqa xmm10, a
    pclmulqdq xmm10, xmm8, 0x11
    pxor xmm6, xmm10
    pshufd xmm10, a, 0x4e
    pxor xmm10, a
    movq xmm9, qword [rdi + GCMK_HKAR + 8*k]
    pclmulqdq xmm10, xmm9, 0x00
    pxor xmm7, xmm10
}

; Fold the Karatsuba middle term into the 256-bit product XMM6:XMM5 and
; reduce it modulo the GCM polynomial (reflected; phase 1 shifts left by
; 63/62/57, phase 2 right by 1/2/7).  Result in XMM0; clobbers XMM5-XMM9.
macro GH_REDUCE {
    pxor xmm7, xmm5
    pxor xmm7, xmm6
    movdqa xmm8, xmm7
    pslldq xmm8, 8
    psrldq xmm7, 8
    pxor xmm5, xmm8
    pxor xmm6, xmm7
    movdqa xmm8, xmm5
    psllq xmm8, 1
    pxor xmm8, xmm5
    psllq xmm8, 5
    pxor xmm8, xmm5
    psllq xmm8, 57
    movdqa xmm9, xmm8
    pslldq xmm9, 8
    psrldq xmm8, 8
    pxor xmm5, xmm9
    pxor xmm6, xmm8
    movdqa xmm9, xmm5
    psrlq xmm9, 5
    pxor xmm9, xmm5
    psrlq xmm9, 1
    pxor xmm9, xmm5
    psrlq xmm9, 1
    pxor xmm6, xmm9
    pxor xmm5, xmm6
    movdqa xmm0, xmm5
}

; Store the Karatsuba half-sum of XMM0 as HKAR entry k (RBX = GCMK).
macro GH_KAR_STORE k {
    pshufd xmm1, xmm0, 0x4e
    pxor xmm1, xmm0
    movq qword [rbx + GCMK_HKAR + 8*k], xmm1
}

; gf128_mul - constant-time GF(2^128) carry-less multiply (non-CLMUL kernel).
; in:  RDI = X (16 bytes, big-endian), RSI = H (16 bytes), RDX = out
; out: out = X * H mod x^128 + x^7 + x^2 + x + 1.  128 fixed iterations.
; clobbers: RAX, RCX, R8-R14 (callee-saved ones are preserved).
gf128_mul:
    push r12
    push r13
    push r14
    mov r8, [rdi]
    bswap r8
    mov r9, [rdi + 8]
    bswap r9
    mov r10, [rsi]
    bswap r10
    mov r11, [rsi + 8]
    bswap r11
    xor r12d, r12d
    xor r13d, r13d
    mov ecx, 128
.bit:
    mov rax, r8
    shr rax, 63
    neg rax
    mov r14, r10
    and r14, rax
    xor r12, r14
    mov r14, r11
    and r14, rax
    xor r13, r14
    mov r14, r11
    and r14, 1
    neg r14
    shrd r11, r10, 1
    shr r10, 1
    mov rax, 0xe100000000000000
    and rax, r14
    xor r10, rax
    shld r8, r9, 1
    shl r9, 1
    dec ecx
    jnz .bit
    mov rax, r12
    bswap rax
    mov [rdx], rax
    mov rax, r13
    bswap rax
    mov [rdx + 8], rax
    pop r14
    pop r13
    pop r12
    xor eax, eax
    ret

; ghash_blocks - absorb whole blocks: Y = (Y ^ X_i) * H for each block.
; in:  RDI = GCMK, RSI = Y (16 bytes, GCM byte order, updated), RDX = data,
;      RCX = block count
; clobbers: caller-saved registers, XMM0-XMM15 (CLMUL).
ghash_blocks:
    test rcx, rcx
    jz .ret
    cmp dword [rdi + AESK_CLMUL], 0
    jne ghash_clmul
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, rdi
.soft:
    mov rax, [r12]
    xor [rbx], rax
    mov rax, [r12 + 8]
    xor [rbx + 8], rax
    mov rdi, rbx
    lea rsi, [r14 + GCMK_H]
    mov rdx, rbx
    call gf128_mul
    add r12, 16
    dec r13
    jnz .soft
    pop r14
    pop r13
    pop r12
    pop rbx
.ret:
    ret

; ghash_clmul - PCLMULQDQ body of ghash_blocks (same arguments, RCX > 0).
; Four blocks per reduction, then single blocks.
ghash_clmul:
    movdqa xmm15, [aes_bswap_mask]
    movdqu xmm0, [rsi]
    pshufb xmm0, xmm15
.four:
    cmp rcx, 4
    jb .one
    movdqu xmm1, [rdx]
    pshufb xmm1, xmm15
    pxor xmm1, xmm0
    movdqu xmm2, [rdx + 16]
    pshufb xmm2, xmm15
    movdqu xmm3, [rdx + 32]
    pshufb xmm3, xmm15
    movdqu xmm4, [rdx + 48]
    pshufb xmm4, xmm15
    GH_MUL_FIRST xmm1, 3
    GH_MUL_ACC xmm2, 2
    GH_MUL_ACC xmm3, 1
    GH_MUL_ACC xmm4, 0
    GH_REDUCE
    add rdx, 64
    sub rcx, 4
    jmp .four
.one:
    test rcx, rcx
    jz .done
    movdqu xmm1, [rdx]
    pshufb xmm1, xmm15
    pxor xmm1, xmm0
    GH_MUL_FIRST xmm1, 0
    GH_REDUCE
    add rdx, 16
    dec rcx
    jmp .one
.done:
    pshufb xmm0, xmm15
    movdqu [rsi], xmm0
    ret

; ghash_padded - absorb LEN bytes, zero-padded to a whole block.
; in:  RDI = GCMK, RSI = Y (updated), RDX = data, RCX = length
; clobbers: caller-saved registers, XMM0-XMM15 (CLMUL).
ghash_padded:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    shr rcx, 4
    call ghash_blocks
    mov r15, r14
    and r15d, 15
    jz .done
    xor eax, eax
    mov [rsp], rax
    mov [rsp + 8], rax
    mov rdi, rsp
    mov rsi, r14
    and rsi, -16
    add rsi, r13
    mov rcx, r15
    rep movsb
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rsp
    mov ecx, 1
    call ghash_blocks
.done:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- AES-GCM ---

; crypto_aes_gcm_init - expand an AES-GCM key: the AES key, H = E_K(0^128)
; and, with CLMUL, the twisted powers H^1..H^4 and their Karatsuba
; half-sums.
; in:  RDI = key (16, 24 or 32 bytes), ESI = 128, 192 or 256, RDX = GCMK
; out: EAX = 0, or 1 on invalid arguments
; clobbers: caller-saved registers, XMM0-XMM15.
crypto_aes_gcm_init:
    push rbx
    sub rsp, 16
    mov rbx, rdx
    call crypto_aes_expand_key
    test eax, eax
    jnz .ret
    xor eax, eax
    mov [rsp], rax
    mov [rsp + 8], rax
    mov rdi, rbx
    mov rsi, rsp
    lea rdx, [rbx + GCMK_H]
    call crypto_aes_encrypt_block
    lea rdi, [rbx + GCMK_HTAB]
    xor eax, eax
    mov ecx, (GCMK_SIZE - GCMK_HTAB) / 8
    rep stosq
    cmp dword [rbx + AESK_CLMUL], 0
    je .ok
    ; rev(H) * x^-1: shift the reflected value left one bit; when the x^0
    ; coefficient falls out, add rev(x^-1) = rev(x^127 + x^6 + x + 1)
    ; = 0xC2000000000000000000000000000001.
    mov rax, [rbx + GCMK_H]
    bswap rax                       ; high qword of rev(H)
    mov rdx, [rbx + GCMK_H + 8]
    bswap rdx                       ; low qword of rev(H)
    mov rcx, rax
    sar rcx, 63
    shld rax, rdx, 1
    shl rdx, 1
    mov r8, rcx
    and r8, 1
    xor rdx, r8
    mov r8, 0xC200000000000000
    and r8, rcx
    xor rax, r8
    mov [rbx + GCMK_HTAB], rdx
    mov [rbx + GCMK_HTAB + 8], rax
    xor rdx, rax
    mov [rbx + GCMK_HKAR], rdx
    ; rev(A x^-1) * rev(B x^-1) reduces to rev(A B x^-1): each product with
    ; the H entry is the next twisted power.
    mov rdi, rbx
    movdqu xmm0, [rbx + GCMK_HTAB]
    movdqa xmm1, xmm0
    GH_MUL_FIRST xmm1, 0
    GH_REDUCE
    movdqu [rbx + GCMK_HTAB + 16], xmm0
    GH_KAR_STORE 1
    movdqa xmm1, xmm0
    GH_MUL_FIRST xmm1, 0
    GH_REDUCE
    movdqu [rbx + GCMK_HTAB + 32], xmm0
    GH_KAR_STORE 2
    movdqa xmm1, xmm0
    GH_MUL_FIRST xmm1, 0
    GH_REDUCE
    movdqu [rbx + GCMK_HTAB + 48], xmm0
    GH_KAR_STORE 3
.ok:
    xor eax, eax
.ret:
    add rsp, 16
    pop rbx
    ret

; gcm_core frame.
GCM_J0    = 0       ; pre-counter block J0, then the tag mask E_K(J0)
GCM_CTR   = 16      ; next counter block
GCM_Y     = 32      ; GHASH accumulator
GCM_TMP   = 48      ; partial block / computed tag
GCM_LENS  = 64      ; [len(A)]_64 || [len(C)]_64
GCM_CLEN  = 80      ; ciphertext length
GCM_FRAME = 88

; gcm_tag - finish GHASH over the ciphertext and the length block and form
; the tag E_K(J0) ^ S in the frame's GCM_TMP.
; in:  RDI = GCMK, RSI = gcm_core frame, RDX = ciphertext, RCX = its length,
;      R8 = AAD length
gcm_tag:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    mov r14, r8
    lea rsi, [r12 + GCM_Y]
    call ghash_padded
    mov rax, r14
    shl rax, 3
    bswap rax
    mov [r12 + GCM_LENS], rax
    mov rax, r13
    shl rax, 3
    bswap rax
    mov [r12 + GCM_LENS + 8], rax
    mov rdi, rbx
    lea rsi, [r12 + GCM_Y]
    lea rdx, [r12 + GCM_LENS]
    mov ecx, 1
    call ghash_blocks
    mov rax, [r12 + GCM_Y]
    xor rax, [r12 + GCM_J0]
    mov [r12 + GCM_TMP], rax
    mov rax, [r12 + GCM_Y + 8]
    xor rax, [r12 + GCM_J0 + 8]
    mov [r12 + GCM_TMP + 8], rax
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; gcm_core - AES-GCM authenticated encryption / decryption (SP 800-38D
; algorithms 4 and 5) over the AEAD block (aead.inc).
; in:  RDI = AEAD block, EDX = 0 seal / 1 open
; out: EAX = 0 success, 1 invalid arguments, 2 authentication failure
gcm_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, GCM_FRAME
    test rdi, rdi
    jz .err1
    mov rbx, rdi
    mov ebp, edx
    mov r12, [rbx + AEAD_KEY]
    test r12, r12
    jz .err1
    cmp qword [rbx + AEAD_NONCE], 0
    je .err1
    mov rcx, 0x2000000000000000     ; bit lengths must fit 64 bits
    mov rax, [rbx + AEAD_NONCE_LEN]
    test rax, rax
    jz .err1
    cmp rax, rcx
    jae .err1
    mov rax, [rbx + AEAD_AAD_LEN]
    cmp rax, rcx
    jae .err1
    test rax, rax
    jz .aadok
    cmp qword [rbx + AEAD_AAD], 0
    je .err1
.aadok:
    mov r13, [rbx + AEAD_SRC]
    mov r14, [rbx + AEAD_LEN]
    mov r15, [rbx + AEAD_DST]
    mov rax, r14
    test ebp, ebp
    jnz .open_args
    mov rcx, [rbx + AEAD_EXTRA]
    test rcx, rcx
    jz .seal_len
    cmp rcx, AEAD_EXTRA_PRESENT
    jb .err1
    cmp rcx, AEAD_EXTRA_PRESENT + 0xff
    ja .err1
    inc rax
.seal_len:
    test r15, r15                   ; the tag always goes to DST
    jz .err1
    test r14, r14
    jz .len_ok
    test r13, r13
    jz .err1
    jmp .len_ok
.open_args:
    test r13, r13                   ; the tag always comes from SRC
    jz .err1
    test r14, r14
    jz .len_ok
    test r15, r15
    jz .err1
.len_ok:
    mov rcx, 0xFFFFFFFE0            ; len(C) <= 2^39 - 256 bits (5.2.1.1)
    cmp rax, rcx
    ja .err1
    mov [rsp + GCM_CLEN], rax
    ; J0 (7.1 step 2)
    cmp qword [rbx + AEAD_NONCE_LEN], 12
    jne .ivlong
    mov rsi, [rbx + AEAD_NONCE]
    mov rax, [rsi]
    mov [rsp + GCM_J0], rax
    mov eax, [rsi + 8]
    mov [rsp + GCM_J0 + 8], eax
    mov dword [rsp + GCM_J0 + 12], 0x01000000
    jmp .j0done
.ivlong:
    xor eax, eax
    mov [rsp + GCM_Y], rax
    mov [rsp + GCM_Y + 8], rax
    mov rdi, r12
    lea rsi, [rsp + GCM_Y]
    mov rdx, [rbx + AEAD_NONCE]
    mov rcx, [rbx + AEAD_NONCE_LEN]
    call ghash_padded
    mov qword [rsp + GCM_LENS], 0
    mov rax, [rbx + AEAD_NONCE_LEN]
    shl rax, 3
    bswap rax
    mov [rsp + GCM_LENS + 8], rax
    mov rdi, r12
    lea rsi, [rsp + GCM_Y]
    lea rdx, [rsp + GCM_LENS]
    mov ecx, 1
    call ghash_blocks
    mov rax, [rsp + GCM_Y]
    mov [rsp + GCM_J0], rax
    mov rax, [rsp + GCM_Y + 8]
    mov [rsp + GCM_J0 + 8], rax
.j0done:
    mov rax, [rsp + GCM_J0]
    mov [rsp + GCM_CTR], rax
    mov rax, [rsp + GCM_J0 + 8]
    mov [rsp + GCM_CTR + 8], rax
    mov eax, [rsp + GCM_CTR + 12]
    bswap eax
    inc eax
    bswap eax
    mov [rsp + GCM_CTR + 12], eax
    mov rdi, r12
    lea rsi, [rsp + GCM_J0]
    lea rdx, [rsp + GCM_J0]
    call crypto_aes_encrypt_block
    xor eax, eax
    mov [rsp + GCM_Y], rax
    mov [rsp + GCM_Y + 8], rax
    mov rdi, r12
    lea rsi, [rsp + GCM_Y]
    mov rdx, [rbx + AEAD_AAD]
    mov rcx, [rbx + AEAD_AAD_LEN]
    call ghash_padded
    test ebp, ebp
    jnz .open
    ; seal: whole blocks straight from SRC to DST, then the partial block
    ; (SRC tail plus the extra byte) through GCM_TMP
    mov rdi, r12
    lea rsi, [rsp + GCM_CTR]
    mov rdx, r13
    mov rcx, r15
    mov r8, r14
    shr r8, 4
    call aes_ctr32
    mov rdx, r14
    and rdx, -16
    mov rax, [rsp + GCM_CLEN]
    cmp rax, rdx
    je .seal_hash
    xor eax, eax
    mov [rsp + GCM_TMP], rax
    mov [rsp + GCM_TMP + 8], rax
    lea rdi, [rsp + GCM_TMP]
    lea rsi, [r13 + rdx]
    mov ecx, r14d
    and ecx, 15
    rep movsb
    mov rax, [rbx + AEAD_EXTRA]
    test eax, AEAD_EXTRA_PRESENT
    jz .seal_tail
    mov [rdi], al
.seal_tail:
    mov rdi, r12
    lea rsi, [rsp + GCM_CTR]
    lea rdx, [rsp + GCM_TMP]
    lea rcx, [rsp + GCM_TMP]
    mov r8d, 1
    call aes_ctr32
    mov rdx, r14
    and rdx, -16
    lea rdi, [r15 + rdx]
    lea rsi, [rsp + GCM_TMP]
    mov rcx, [rsp + GCM_CLEN]
    sub rcx, rdx
    rep movsb
.seal_hash:
    mov rdi, r12
    mov rsi, rsp
    mov rdx, r15
    mov rcx, [rsp + GCM_CLEN]
    mov r8, [rbx + AEAD_AAD_LEN]
    call gcm_tag
    mov rax, [rsp + GCM_CLEN]
    mov rcx, [rsp + GCM_TMP]
    mov [r15 + rax], rcx
    mov rcx, [rsp + GCM_TMP + 8]
    mov [r15 + rax + 8], rcx
    jmp .ok
.open:
    ; open: authenticate SRC first, decrypt into DST only on success
    mov rdi, r12
    mov rsi, rsp
    mov rdx, r13
    mov rcx, r14
    mov r8, [rbx + AEAD_AAD_LEN]
    call gcm_tag
    lea rdi, [rsp + GCM_TMP]
    lea rsi, [r13 + r14]
    mov edx, 16
    call crypto_ct_memcmp
    test eax, eax
    jnz .err2
    mov rdi, r12
    lea rsi, [rsp + GCM_CTR]
    mov rdx, r13
    mov rcx, r15
    mov r8, r14
    shr r8, 4
    call aes_ctr32
    mov ecx, r14d
    and ecx, 15
    jz .ok
    mov rdx, r14
    and rdx, -16
    lea rdi, [rsp + GCM_TMP]
    lea rsi, [r13 + rdx]
    rep movsb
    mov rdi, r12
    lea rsi, [rsp + GCM_CTR]
    lea rdx, [rsp + GCM_TMP]
    lea rcx, [rsp + GCM_TMP]
    mov r8d, 1
    call aes_ctr32
    mov rdx, r14
    and rdx, -16
    lea rdi, [r15 + rdx]
    lea rsi, [rsp + GCM_TMP]
    mov ecx, r14d
    and ecx, 15
    rep movsb
.ok:
    xor eax, eax
    jmp .ret
.err2:
    mov eax, 2
    jmp .ret
.err1:
    mov eax, 1
.ret:
    ; the frame holds E_K(J0) and keystream: wipe it
    mov rdi, rsp
    mov edx, eax
    xor eax, eax
    mov ecx, GCM_FRAME / 8
    rep stosq
    mov eax, edx
    add rsp, GCM_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; crypto_aes_gcm_seal - AES-GCM authenticated encryption.
; in:  RDI = AEAD block (AEAD_KEY = GCMK); NONCE_LEN may be any nonzero
;      length (12 is the fast J0 path)
; out: EAX = 0, or 1 on invalid arguments.  Ciphertext of SRC (plus the
;      extra byte) to DST, tag after it.  SRC/DST may alias exactly.
; clobbers: caller-saved registers, XMM0-XMM15.
crypto_aes_gcm_seal:
    xor edx, edx
    jmp gcm_core

; crypto_aes_gcm_open - AES-GCM decryption and verification.
; in:  RDI = AEAD block; SRC holds LEN ciphertext bytes then the tag
; out: EAX = 0 success, 1 invalid arguments, 2 authentication failure.
;      DST is written only after the tag matches.
; clobbers: caller-saved registers, XMM0-XMM15.
crypto_aes_gcm_open:
    mov edx, 1
    jmp gcm_core

section '.rodata' align 16
aes_bswap_mask:
    db 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0
aes_ctr_one:
    dd 1, 0, 0, 0
aes_sbox:
    db 0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76
    db 0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0
    db 0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15
    db 0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75
    db 0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84
    db 0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf
    db 0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8
    db 0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2
    db 0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73
    db 0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb
    db 0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79
    db 0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08
    db 0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a
    db 0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e
    db 0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf
    db 0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16

aes_inv_sbox:
    db 0x52,0x09,0x6a,0xd5,0x30,0x36,0xa5,0x38,0xbf,0x40,0xa3,0x9e,0x81,0xf3,0xd7,0xfb
    db 0x7c,0xe3,0x39,0x82,0x9b,0x2f,0xff,0x87,0x34,0x8e,0x43,0x44,0xc4,0xde,0xe9,0xcb
    db 0x54,0x7b,0x94,0x32,0xa6,0xc2,0x23,0x3d,0xee,0x4c,0x95,0x0b,0x42,0xfa,0xc3,0x4e
    db 0x08,0x2e,0xa1,0x66,0x28,0xd9,0x24,0xb2,0x76,0x5b,0xa2,0x49,0x6d,0x8b,0xd1,0x25
    db 0x72,0xf8,0xf6,0x64,0x86,0x68,0x98,0x16,0xd4,0xa4,0x5c,0xcc,0x5d,0x65,0xb6,0x92
    db 0x6c,0x70,0x48,0x50,0xfd,0xed,0xb9,0xda,0x5e,0x15,0x46,0x57,0xa7,0x8d,0x9d,0x84
    db 0x90,0xd8,0xab,0x00,0x8c,0xbc,0xd3,0x0a,0xf7,0xe4,0x58,0x05,0xb8,0xb3,0x45,0x06
    db 0xd0,0x2c,0x1e,0x8f,0xca,0x3f,0x0f,0x02,0xc1,0xaf,0xbd,0x03,0x01,0x13,0x8a,0x6b
    db 0x3a,0x91,0x11,0x41,0x4f,0x67,0xdc,0xea,0x97,0xf2,0xcf,0xce,0xf0,0xb4,0xe6,0x73
    db 0x96,0xac,0x74,0x22,0xe7,0xad,0x35,0x85,0xe2,0xf9,0x37,0xe8,0x1c,0x75,0xdf,0x6e
    db 0x47,0xf1,0x1a,0x71,0x1d,0x29,0xc5,0x89,0x6f,0xb7,0x62,0x0e,0xaa,0x18,0xbe,0x1b
    db 0xfc,0x56,0x3e,0x4b,0xc6,0xd2,0x79,0x20,0x9a,0xdb,0xc0,0xfe,0x78,0xcd,0x5a,0xf4
    db 0x1f,0xdd,0xa8,0x33,0x88,0x07,0xc7,0x31,0xb1,0x12,0x10,0x59,0x27,0x80,0xec,0x5f
    db 0x60,0x51,0x7f,0xa9,0x19,0xb5,0x4a,0x0d,0x2d,0xe5,0x7a,0x9f,0x93,0xc9,0x9c,0xef
    db 0xa0,0xe0,0x3b,0x4d,0xae,0x2a,0xf5,0xb0,0xc8,0xeb,0xbb,0x3c,0x83,0x53,0x99,0x61
    db 0x17,0x2b,0x04,0x7e,0xba,0x77,0xd6,0x26,0xe1,0x69,0x14,0x63,0x55,0x21,0x0c,0x7d

aes_t9:
    db 0x00,0x09,0x12,0x1b,0x24,0x2d,0x36,0x3f,0x48,0x41,0x5a,0x53,0x6c,0x65,0x7e,0x77
    db 0x90,0x99,0x82,0x8b,0xb4,0xbd,0xa6,0xaf,0xd8,0xd1,0xca,0xc3,0xfc,0xf5,0xee,0xe7
    db 0x3b,0x32,0x29,0x20,0x1f,0x16,0x0d,0x04,0x73,0x7a,0x61,0x68,0x57,0x5e,0x45,0x4c
    db 0xab,0xa2,0xb9,0xb0,0x8f,0x86,0x9d,0x94,0xe3,0xea,0xf1,0xf8,0xc7,0xce,0xd5,0xdc
    db 0x76,0x7f,0x64,0x6d,0x52,0x5b,0x40,0x49,0x3e,0x37,0x2c,0x25,0x1a,0x13,0x08,0x01
    db 0xe6,0xef,0xf4,0xfd,0xc2,0xcb,0xd0,0xd9,0xae,0xa7,0xbc,0xb5,0x8a,0x83,0x98,0x91
    db 0x4d,0x44,0x5f,0x56,0x69,0x60,0x7b,0x72,0x05,0x0c,0x17,0x1e,0x21,0x28,0x33,0x3a
    db 0xdd,0xd4,0xcf,0xc6,0xf9,0xf0,0xeb,0xe2,0x95,0x9c,0x87,0x8e,0xb1,0xb8,0xa3,0xaa
    db 0xec,0xe5,0xfe,0xf7,0xc8,0xc1,0xda,0xd3,0xa4,0xad,0xb6,0xbf,0x80,0x89,0x92,0x9b
    db 0x7c,0x75,0x6e,0x67,0x58,0x51,0x4a,0x43,0x34,0x3d,0x26,0x2f,0x10,0x19,0x02,0x0b
    db 0xd7,0xde,0xc5,0xcc,0xf3,0xfa,0xe1,0xe8,0x9f,0x96,0x8d,0x84,0xbb,0xb2,0xa9,0xa0
    db 0x47,0x4e,0x55,0x5c,0x63,0x6a,0x71,0x78,0x0f,0x06,0x1d,0x14,0x2b,0x22,0x39,0x30
    db 0x9a,0x93,0x88,0x81,0xbe,0xb7,0xac,0xa5,0xd2,0xdb,0xc0,0xc9,0xf6,0xff,0xe4,0xed
    db 0x0a,0x03,0x18,0x11,0x2e,0x27,0x3c,0x35,0x42,0x4b,0x50,0x59,0x66,0x6f,0x74,0x7d
    db 0xa1,0xa8,0xb3,0xba,0x85,0x8c,0x97,0x9e,0xe9,0xe0,0xfb,0xf2,0xcd,0xc4,0xdf,0xd6
    db 0x31,0x38,0x23,0x2a,0x15,0x1c,0x07,0x0e,0x79,0x70,0x6b,0x62,0x5d,0x54,0x4f,0x46

aes_t11:
    db 0x00,0x0b,0x16,0x1d,0x2c,0x27,0x3a,0x31,0x58,0x53,0x4e,0x45,0x74,0x7f,0x62,0x69
    db 0xb0,0xbb,0xa6,0xad,0x9c,0x97,0x8a,0x81,0xe8,0xe3,0xfe,0xf5,0xc4,0xcf,0xd2,0xd9
    db 0x7b,0x70,0x6d,0x66,0x57,0x5c,0x41,0x4a,0x23,0x28,0x35,0x3e,0x0f,0x04,0x19,0x12
    db 0xcb,0xc0,0xdd,0xd6,0xe7,0xec,0xf1,0xfa,0x93,0x98,0x85,0x8e,0xbf,0xb4,0xa9,0xa2
    db 0xf6,0xfd,0xe0,0xeb,0xda,0xd1,0xcc,0xc7,0xae,0xa5,0xb8,0xb3,0x82,0x89,0x94,0x9f
    db 0x46,0x4d,0x50,0x5b,0x6a,0x61,0x7c,0x77,0x1e,0x15,0x08,0x03,0x32,0x39,0x24,0x2f
    db 0x8d,0x86,0x9b,0x90,0xa1,0xaa,0xb7,0xbc,0xd5,0xde,0xc3,0xc8,0xf9,0xf2,0xef,0xe4
    db 0x3d,0x36,0x2b,0x20,0x11,0x1a,0x07,0x0c,0x65,0x6e,0x73,0x78,0x49,0x42,0x5f,0x54
    db 0xf7,0xfc,0xe1,0xea,0xdb,0xd0,0xcd,0xc6,0xaf,0xa4,0xb9,0xb2,0x83,0x88,0x95,0x9e
    db 0x47,0x4c,0x51,0x5a,0x6b,0x60,0x7d,0x76,0x1f,0x14,0x09,0x02,0x33,0x38,0x25,0x2e
    db 0x8c,0x87,0x9a,0x91,0xa0,0xab,0xb6,0xbd,0xd4,0xdf,0xc2,0xc9,0xf8,0xf3,0xee,0xe5
    db 0x3c,0x37,0x2a,0x21,0x10,0x1b,0x06,0x0d,0x64,0x6f,0x72,0x79,0x48,0x43,0x5e,0x55
    db 0x01,0x0a,0x17,0x1c,0x2d,0x26,0x3b,0x30,0x59,0x52,0x4f,0x44,0x75,0x7e,0x63,0x68
    db 0xb1,0xba,0xa7,0xac,0x9d,0x96,0x8b,0x80,0xe9,0xe2,0xff,0xf4,0xc5,0xce,0xd3,0xd8
    db 0x7a,0x71,0x6c,0x67,0x56,0x5d,0x40,0x4b,0x22,0x29,0x34,0x3f,0x0e,0x05,0x18,0x13
    db 0xca,0xc1,0xdc,0xd7,0xe6,0xed,0xf0,0xfb,0x92,0x99,0x84,0x8f,0xbe,0xb5,0xa8,0xa3

aes_t13:
    db 0x00,0x0d,0x1a,0x17,0x34,0x39,0x2e,0x23,0x68,0x65,0x72,0x7f,0x5c,0x51,0x46,0x4b
    db 0xd0,0xdd,0xca,0xc7,0xe4,0xe9,0xfe,0xf3,0xb8,0xb5,0xa2,0xaf,0x8c,0x81,0x96,0x9b
    db 0xbb,0xb6,0xa1,0xac,0x8f,0x82,0x95,0x98,0xd3,0xde,0xc9,0xc4,0xe7,0xea,0xfd,0xf0
    db 0x6b,0x66,0x71,0x7c,0x5f,0x52,0x45,0x48,0x03,0x0e,0x19,0x14,0x37,0x3a,0x2d,0x20
    db 0x6d,0x60,0x77,0x7a,0x59,0x54,0x43,0x4e,0x05,0x08,0x1f,0x12,0x31,0x3c,0x2b,0x26
    db 0xbd,0xb0,0xa7,0xaa,0x89,0x84,0x93,0x9e,0xd5,0xd8,0xcf,0xc2,0xe1,0xec,0xfb,0xf6
    db 0xd6,0xdb,0xcc,0xc1,0xe2,0xef,0xf8,0xf5,0xbe,0xb3,0xa4,0xa9,0x8a,0x87,0x90,0x9d
    db 0x06,0x0b,0x1c,0x11,0x32,0x3f,0x28,0x25,0x6e,0x63,0x74,0x79,0x5a,0x57,0x40,0x4d
    db 0xda,0xd7,0xc0,0xcd,0xee,0xe3,0xf4,0xf9,0xb2,0xbf,0xa8,0xa5,0x86,0x8b,0x9c,0x91
    db 0x0a,0x07,0x10,0x1d,0x3e,0x33,0x24,0x29,0x62,0x6f,0x78,0x75,0x56,0x5b,0x4c,0x41
    db 0x61,0x6c,0x7b,0x76,0x55,0x58,0x4f,0x42,0x09,0x04,0x13,0x1e,0x3d,0x30,0x27,0x2a
    db 0xb1,0xbc,0xab,0xa6,0x85,0x88,0x9f,0x92,0xd9,0xd4,0xc3,0xce,0xed,0xe0,0xf7,0xfa
    db 0xb7,0xba,0xad,0xa0,0x83,0x8e,0x99,0x94,0xdf,0xd2,0xc5,0xc8,0xeb,0xe6,0xf1,0xfc
    db 0x67,0x6a,0x7d,0x70,0x53,0x5e,0x49,0x44,0x0f,0x02,0x15,0x18,0x3b,0x36,0x21,0x2c
    db 0x0c,0x01,0x16,0x1b,0x38,0x35,0x22,0x2f,0x64,0x69,0x7e,0x73,0x50,0x5d,0x4a,0x47
    db 0xdc,0xd1,0xc6,0xcb,0xe8,0xe5,0xf2,0xff,0xb4,0xb9,0xae,0xa3,0x80,0x8d,0x9a,0x97

aes_t14:
    db 0x00,0x0e,0x1c,0x12,0x38,0x36,0x24,0x2a,0x70,0x7e,0x6c,0x62,0x48,0x46,0x54,0x5a
    db 0xe0,0xee,0xfc,0xf2,0xd8,0xd6,0xc4,0xca,0x90,0x9e,0x8c,0x82,0xa8,0xa6,0xb4,0xba
    db 0xdb,0xd5,0xc7,0xc9,0xe3,0xed,0xff,0xf1,0xab,0xa5,0xb7,0xb9,0x93,0x9d,0x8f,0x81
    db 0x3b,0x35,0x27,0x29,0x03,0x0d,0x1f,0x11,0x4b,0x45,0x57,0x59,0x73,0x7d,0x6f,0x61
    db 0xad,0xa3,0xb1,0xbf,0x95,0x9b,0x89,0x87,0xdd,0xd3,0xc1,0xcf,0xe5,0xeb,0xf9,0xf7
    db 0x4d,0x43,0x51,0x5f,0x75,0x7b,0x69,0x67,0x3d,0x33,0x21,0x2f,0x05,0x0b,0x19,0x17
    db 0x76,0x78,0x6a,0x64,0x4e,0x40,0x52,0x5c,0x06,0x08,0x1a,0x14,0x3e,0x30,0x22,0x2c
    db 0x96,0x98,0x8a,0x84,0xae,0xa0,0xb2,0xbc,0xe6,0xe8,0xfa,0xf4,0xde,0xd0,0xc2,0xcc
    db 0x41,0x4f,0x5d,0x53,0x79,0x77,0x65,0x6b,0x31,0x3f,0x2d,0x23,0x09,0x07,0x15,0x1b
    db 0xa1,0xaf,0xbd,0xb3,0x99,0x97,0x85,0x8b,0xd1,0xdf,0xcd,0xc3,0xe9,0xe7,0xf5,0xfb
    db 0x9a,0x94,0x86,0x88,0xa2,0xac,0xbe,0xb0,0xea,0xe4,0xf6,0xf8,0xd2,0xdc,0xce,0xc0
    db 0x7a,0x74,0x66,0x68,0x42,0x4c,0x5e,0x50,0x0a,0x04,0x16,0x18,0x32,0x3c,0x2e,0x20
    db 0xec,0xe2,0xf0,0xfe,0xd4,0xda,0xc8,0xc6,0x9c,0x92,0x80,0x8e,0xa4,0xaa,0xb8,0xb6
    db 0x0c,0x02,0x10,0x1e,0x34,0x3a,0x28,0x26,0x7c,0x72,0x60,0x6e,0x44,0x4a,0x58,0x56
    db 0x37,0x39,0x2b,0x25,0x0f,0x01,0x13,0x1d,0x47,0x49,0x5b,0x55,0x7f,0x71,0x63,0x6d
    db 0xd7,0xd9,0xcb,0xc5,0xef,0xe1,0xf3,0xfd,0xa7,0xa9,0xbb,0xb5,0x9f,0x91,0x83,0x8d

aes_rcon:
    db 0x00,0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36

