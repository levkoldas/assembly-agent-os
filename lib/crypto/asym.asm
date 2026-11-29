; crypto_asym.asm - first-party asymmetric cryptography for the kernel.
;
; No allocation and no libc. Shared SHA-2/SHA-3 primitives come from their
; owning modules. All buffers are
; caller owned.  System V AMD64 calling convention: arguments in RDI, RSI, RDX,
; RCX, R8, R9 and then the stack ([rsp+8] for the seventh argument after the
; return address); RBX, RBP, R12-R15 preserved; status in EAX (0 = success).
;
; Secret-dependent field/scalar arithmetic never branches and never uses
; secret-dependent table indices.  Public-key verification paths may branch on
; public inputs only.  Every length argument is bounded and validated.
;
; Exported API (signatures documented at each label):
;   x25519_scalarmult(rdi=out32, rsi=scalar32, rdx=u32)
;   x25519_keypair(rdi=priv32, rsi=pub32)
;   ed25519_verify(rdi=pub32, rsi=msg, rdx=msglen, rcx=sig64)
;   ed25519_sign(rdi=sig64, rsi=priv64, rdx=msg, rcx=msglen)
;   p256_ecdsa_verify(rdi=pub64, rsi=hash32, rdx=sig64)
;   p256_ecdh(rdi=out64, rsi=priv32, rdx=peer64)
;   p256_keypair(rdi=priv32, rsi=pub64)
;   rsa_pkcs1_v15_verify(rdi=n, rsi=nlen, rdx=e, rcx=elen, r8=msg, r9=msglen,
;                        [rsp+8]=sig, [rsp+16]=siglen)
;   rsa_pss_sha256_verify(...same argument layout...)
;   mlkem768_keypair(rdi=ek1184, rsi=dk2400, rdx=seed64)
;   mlkem768_encaps(rdi=ct1088, rsi=K32, rdx=ek1184, rcx=m32)
;   mlkem768_decaps(rdi=K32, rsi=ct1088, rdx=dk2400)
;   argon2id_hash(rdi=out, rsi=outlen, rdx=password, rcx=pwlen,
;                 r8=salt, r9=saltlen, [rsp+8]=params,
;                 [rsp+16]=workspace, [rsp+24]=workspace_bytes)
;   argon2id_workspace_size(rdi=params) -> RAX required bytes, or 0
;   crypto_asym_self_test() -> 0 on success, otherwise the first failing id
;                            (assembled only with BOOT_DIAGNOSTICS).
;
; Notes:
;  * x25519_keypair clamps and stores the 32-byte scalar in priv32.
;  * ed25519 priv64 is seed(32) || public_key(32), as in OpenSSH/RFC 8032.
;  * p256 pub64 is X||Y, each big-endian 32 bytes; ECDH output is X||Y
;    big-endian.  Signatures are r||s, 32 bytes each, big-endian.
;  * RSA moduli are limited to 4096 bits and the public exponent to 64 bits.
;    PKCS#1 v1.5 verification uses SHA-256 DigestInfo; PSS uses SHA-256,
;    MGF1-SHA256 and a 32-byte salt.
;  * argon2id params: u32 time_cost, u32 memory_kib, u32 parallelism,
;    u32 taglen (taglen <= outlen; parallelism <= 8).  The caller supplies a
;    workspace of argon2id_workspace_size(params) bytes with exclusive
;    ownership; there is no module-global scratch.
;  * ML-KEM-768 follows FIPS 203 final: shared secret K = K-bar, implicit
;    rejection K = SHAKE256(z || c, 32).

format ELF64
use64

include 'lib/crypto/sha3.inc'

extrn keccak_f1600
extrn keccak_init
extrn keccak_absorb
extrn keccak_final
extrn keccak_squeeze
extrn sha3_256
extrn sha3_512
if defined BOOT_DIAGNOSTICS
extrn shake128
end if
extrn shake256

section '.text' executable

public x25519_scalarmult
public x25519_keypair
if defined BOOT_DIAGNOSTICS
public crypto_asym_self_test
end if
public mlkem768_keypair
public mlkem768_encaps
public mlkem768_decaps
public argon2id_hash
public argon2id_workspace_size

public p256_ecdsa_verify
public rsa_pkcs1_v15_verify
public rsa_pss_sha256_verify
public p256_ecdh
public p256_keypair
public ed25519_sign
public ed25519_verify

; ------------------------------------------------------------ SHA-256 core ---
; One owner: crypto.asm implements SHA-256.  The asymmetric module composes
; those routines instead of carrying a second compression core and constants.
extrn crypto_sha256_init
extrn crypto_sha256_update
extrn crypto_sha256_final
extrn crypto_sha256
extrn crypto_sha512_init
extrn crypto_sha512_update
extrn crypto_sha512_final
extrn crypto_sha512

ax_sha256_init    = crypto_sha256_init
ax_sha256_update  = crypto_sha256_update
ax_sha256_final   = crypto_sha256_final
ax_sha256         = crypto_sha256
ax_sha512_init    = crypto_sha512_init
ax_sha512_update  = crypto_sha512_update
ax_sha512_final   = crypto_sha512_final
ax_sha512         = crypto_sha512

; ------------------------------------------------------------ SHA-512 core ---
; SHA-512 is owned by crypto.asm as well; see the aliases above.

; ------------------------------------------------------------ BLAKE2b core ---
; Context: h[8] @0, t[2] @64, buf[128] @80, buflen @208, outlen @212.
B2B_H      = 0
B2B_T      = 64
B2B_BUF    = 80
B2B_BUFLEN = 208
B2B_OUTLEN = 212
B2B_SIZE   = 216

; G mixing on v held at [rsp + idx*8]; message words in r8/r9.
macro B2G a, b, c, d {
    mov rax, [rsp + a*8]
    add rax, [rsp + b*8]
    add rax, r8
    mov [rsp + a*8], rax
    mov rdx, [rsp + d*8]
    xor rdx, rax
    ror rdx, 32
    mov [rsp + d*8], rdx
    mov rcx, [rsp + c*8]
    add rcx, rdx
    mov [rsp + c*8], rcx
    mov rdx, [rsp + b*8]
    xor rdx, rcx
    ror rdx, 24
    mov [rsp + b*8], rdx
    mov rax, [rsp + a*8]
    add rax, rdx
    add rax, r9
    mov [rsp + a*8], rax
    mov rcx, [rsp + d*8]
    xor rcx, rax
    ror rcx, 16
    mov [rsp + d*8], rcx
    mov rdx, [rsp + c*8]
    add rdx, rcx
    mov [rsp + c*8], rdx
    mov rcx, [rsp + b*8]
    xor rcx, rdx
    ror rcx, 63
    mov [rsp + b*8], rcx
}

; ax_blake2b_init - RDI = ctx, ESI = output length (1..64).
ax_blake2b_init:
    test rdi, rdi
    jz .err
    mov eax, esi
    test eax, eax
    jz .err
    cmp eax, 64
    ja .err
    mov [rdi + B2B_OUTLEN], eax
    mov rax, 0x6a09e667f3bcc908
    mov [rdi + B2B_H + 0], rax
    mov rax, 0xbb67ae8584caa73b
    mov [rdi + B2B_H + 8], rax
    mov rax, 0x3c6ef372fe94f82b
    mov [rdi + B2B_H + 16], rax
    mov rax, 0xa54ff53a5f1d36f1
    mov [rdi + B2B_H + 24], rax
    mov rax, 0x510e527fade682d1
    mov [rdi + B2B_H + 32], rax
    mov rax, 0x9b05688c2b3e6c1f
    mov [rdi + B2B_H + 40], rax
    mov rax, 0x1f83d9abfb41bd6b
    mov [rdi + B2B_H + 48], rax
    mov rax, 0x5be0cd19137e2179
    mov [rdi + B2B_H + 56], rax
    movzx eax, byte [rdi + B2B_OUTLEN]
    xor eax, 0x01010000
    xor [rdi + B2B_H], rax
    mov qword [rdi + B2B_T], 0
    mov qword [rdi + B2B_T + 8], 0
    mov dword [rdi + B2B_BUFLEN], 0
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; ax_blake2b_compress - RDI = ctx, RSI = 128-byte block, EDX = final flag.
ax_blake2b_compress:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 0x110
    mov [rsp + 0x100], rdi
    mov r12, rsi
    xor ecx, ecx
.ldh:
    mov rax, [rdi + rcx*8]
    mov [rsp + rcx*8], rax
    inc ecx
    cmp ecx, 8
    jb .ldh
    lea rbx, [ax_blake2b_iv]
    xor ecx, ecx
.ldiv:
    mov rax, [rbx + rcx*8]
    mov [rsp + 64 + rcx*8], rax
    inc ecx
    cmp ecx, 8
    jb .ldiv
    mov rax, [rdi + B2B_T]
    xor [rsp + 96], rax
    mov rax, [rdi + B2B_T + 8]
    xor [rsp + 104], rax
    test edx, edx
    jz .nofinal
    not qword [rsp + 112]
.nofinal:
    xor ecx, ecx
.ldm:
    mov rax, [r12 + rcx*8]
    mov [rsp + 128 + rcx*8], rax
    inc ecx
    cmp ecx, 16
    jb .ldm
    lea rbp, [ax_blake2b_sigma]
    xor r15d, r15d
.round:
    mov r13, r15
    shl r13, 4
    movzx eax, byte [rbp + r13 + 0]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 1]
    mov r9, [rsp + 128 + rax*8]
    B2G 0, 4, 8, 12
    movzx eax, byte [rbp + r13 + 2]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 3]
    mov r9, [rsp + 128 + rax*8]
    B2G 1, 5, 9, 13
    movzx eax, byte [rbp + r13 + 4]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 5]
    mov r9, [rsp + 128 + rax*8]
    B2G 2, 6, 10, 14
    movzx eax, byte [rbp + r13 + 6]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 7]
    mov r9, [rsp + 128 + rax*8]
    B2G 3, 7, 11, 15
    movzx eax, byte [rbp + r13 + 8]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 9]
    mov r9, [rsp + 128 + rax*8]
    B2G 0, 5, 10, 15
    movzx eax, byte [rbp + r13 + 10]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 11]
    mov r9, [rsp + 128 + rax*8]
    B2G 1, 6, 11, 12
    movzx eax, byte [rbp + r13 + 12]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 13]
    mov r9, [rsp + 128 + rax*8]
    B2G 2, 7, 8, 13
    movzx eax, byte [rbp + r13 + 14]
    mov r8, [rsp + 128 + rax*8]
    movzx eax, byte [rbp + r13 + 15]
    mov r9, [rsp + 128 + rax*8]
    B2G 3, 4, 9, 14
    inc r15d
    cmp r15d, 12
    jb .round
    mov rdi, [rsp + 0x100]
    xor ecx, ecx
.xor:
    mov rax, [rsp + rcx*8]
    xor rax, [rsp + 64 + rcx*8]
    xor [rdi + rcx*8], rax
    inc ecx
    cmp ecx, 8
    jb .xor
    add rsp, 0x110
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_blake2b_update - RDI = ctx, RSI = data, RDX = len.
ax_blake2b_update:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.loop:
    test r13, r13
    jz .done
    mov r14d, [rbx + B2B_BUFLEN]
    cmp r14d, 128
    jne .space
    add qword [rbx + B2B_T], 128
    adc qword [rbx + B2B_T + 8], 0
    mov rdi, rbx
    lea rsi, [rbx + B2B_BUF]
    xor edx, edx
    call ax_blake2b_compress
    xor r14d, r14d
    mov [rbx + B2B_BUFLEN], r14d
.space:
    mov r15, 128
    sub r15, r14
    cmp r13, r15
    jbe .take
    jmp .takelen
.take:
    mov r15, r13
.takelen:
    lea rdi, [rbx + B2B_BUF]
    add rdi, r14
    mov rsi, r12
    mov rcx, r15
    rep movsb
    add [rbx + B2B_BUFLEN], r15d
    add r12, r15
    sub r13, r15
    jmp .loop
.done:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_blake2b_final - RDI = ctx, RSI = output (outlen bytes).
ax_blake2b_final:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, [rbx + B2B_BUFLEN]
    add qword [rbx + B2B_T], r13
    adc qword [rbx + B2B_T + 8], 0
    lea rdi, [rbx + B2B_BUF]
    add rdi, r13
    mov ecx, 128
    sub ecx, r13d
    xor eax, eax
    rep stosb
    mov rdi, rbx
    lea rsi, [rbx + B2B_BUF]
    mov edx, 1
    call ax_blake2b_compress
    mov r13d, [rbx + B2B_OUTLEN]
    xor edx, edx
.copy:
    cmp edx, r13d
    jae .done
    mov eax, edx
    shr eax, 3
    mov r10, [rbx + rax*8]
    mov ecx, edx
    and ecx, 7
    shl ecx, 3
    shr r10, cl
    mov [r12 + rdx], r10b
    inc edx
    jmp .copy
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

if defined BOOT_DIAGNOSTICS
; ax_blake2b - RDI = data, RSI = len, RDX = out, ECX = outlen.
ax_blake2b:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, B2B_SIZE + 8
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    mov r14d, ecx
    mov rdi, rsp
    mov esi, r14d
    call ax_blake2b_init
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r13
    call ax_blake2b_update
    mov rdi, rsp
    mov rsi, r12
    call ax_blake2b_final
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, B2B_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
end if

; ------------------------------------------------------------- X25519 ---
; Field element: 4 x u64 little-endian, always reduced mod p = 2^255-19.

; ax_fe_add - RDI = out, RSI = a, RDX = b.
ax_fe_add:
    mov r8, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    add r8, [rdx]
    adc r9, [rdx + 8]
    adc r10, [rdx + 16]
    adc r11, [rdx + 24]
    mov rax, r8
    mov rcx, r9
    mov rdx, r10
    mov rsi, r11
    sub rax, [ax_fe_p]
    sbb rcx, [ax_fe_p + 8]
    sbb rdx, [ax_fe_p + 16]
    sbb rsi, [ax_fe_p + 24]
    cmovc rax, r8
    cmovc rcx, r9
    cmovc rdx, r10
    cmovc rsi, r11
    mov [rdi], rax
    mov [rdi + 8], rcx
    mov [rdi + 16], rdx
    mov [rdi + 24], rsi
    ret

; ax_fe_sub - RDI = out, RSI = a, RDX = b.
ax_fe_sub:
    mov r8, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    sub r8, [rdx]
    sbb r9, [rdx + 8]
    sbb r10, [rdx + 16]
    sbb r11, [rdx + 24]
    sbb rdx, rdx                ; mask = -borrow
    mov rax, [ax_fe_p]
    and rax, rdx
    mov rcx, [ax_fe_p + 8]
    and rcx, rdx
    mov rsi, [ax_fe_p + 16]
    and rsi, rdx
    and rdx, [ax_fe_p + 24]
    add r8, rax
    adc r9, rcx
    adc r10, rsi
    adc r11, rdx
    mov [rdi], r8
    mov [rdi + 8], r9
    mov [rdi + 16], r10
    mov [rdi + 24], r11
    ret

; ax_fe_mul - RDI = out, RSI = a, RDX = b (aliasing allowed).
ax_fe_mul:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov rbx, rsi
    mov rbp, rdx
    mov [rsp + 104], rdi
    xor eax, eax
    mov [rsp + 0], rax
    mov [rsp + 8], rax
    mov [rsp + 16], rax
    mov [rsp + 24], rax
    mov [rsp + 32], rax
    mov [rsp + 40], rax
    mov [rsp + 48], rax
    mov [rsp + 56], rax
    xor r12d, r12d
.outer:
    xor r13d, r13d
    xor r14d, r14d
.inner:
    mov rax, [rbx + r14*8]
    mul qword [rbp + r12*8]
    lea rcx, [r12 + r14]
    add rax, [rsp + rcx*8]
    adc rdx, 0
    add rax, r13
    adc rdx, 0
    mov [rsp + rcx*8], rax
    mov r13, rdx
    inc r14
    cmp r14, 4
    jb .inner
    lea rcx, [r12 + 4]
    mov [rsp + rcx*8], r13
    inc r12
    cmp r12, 4
    jb .outer
    ; u[0..4] = 38 * hi
    xor r13d, r13d
    xor r14d, r14d
.hi:
    mov rax, [rsp + 32 + r14*8]
    mov ecx, 38
    mul rcx
    add rax, r13
    adc rdx, 0
    mov [rsp + 64 + r14*8], rax
    mov r13, rdx
    inc r14
    cmp r14, 4
    jb .hi
    mov [rsp + 96], r13
    ; u += lo
    mov rax, [rsp + 0]
    add [rsp + 64], rax
    mov rax, [rsp + 8]
    adc [rsp + 72], rax
    mov rax, [rsp + 16]
    adc [rsp + 80], rax
    mov rax, [rsp + 24]
    adc [rsp + 88], rax
    adc qword [rsp + 96], 0
    ; fold u[4] * 38
    mov rax, [rsp + 96]
    mov ecx, 38
    mul rcx
    add [rsp + 64], rax
    adc [rsp + 72], rdx
    adc qword [rsp + 80], 0
    adc qword [rsp + 88], 0
    setc al
    movzx eax, al
    imul rax, rax, 38
    add [rsp + 64], rax
    adc qword [rsp + 72], 0
    adc qword [rsp + 80], 0
    adc qword [rsp + 88], 0
    setc al
    movzx eax, al
    imul rax, rax, 38
    add [rsp + 64], rax
    adc qword [rsp + 72], 0
    adc qword [rsp + 80], 0
    adc qword [rsp + 88], 0
    ; two conditional subtractions of p
    mov r8, [rsp + 64]
    mov r9, [rsp + 72]
    mov r10, [rsp + 80]
    mov r11, [rsp + 88]
    mov rax, r8
    mov rcx, r9
    mov rdx, r10
    mov rsi, r11
    sub rax, [ax_fe_p]
    sbb rcx, [ax_fe_p + 8]
    sbb rdx, [ax_fe_p + 16]
    sbb rsi, [ax_fe_p + 24]
    cmovc rax, r8
    cmovc rcx, r9
    cmovc rdx, r10
    cmovc rsi, r11
    mov r8, rax
    mov r9, rcx
    mov r10, rdx
    mov r11, rsi
    sub rax, [ax_fe_p]
    sbb rcx, [ax_fe_p + 8]
    sbb rdx, [ax_fe_p + 16]
    sbb rsi, [ax_fe_p + 24]
    cmovc rax, r8
    cmovc rcx, r9
    cmovc rdx, r10
    cmovc rsi, r11
    mov rdi, [rsp + 104]
    mov [rdi], rax
    mov [rdi + 8], rcx
    mov [rdi + 16], rdx
    mov [rdi + 24], rsi
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_fe_sq - RDI = out, RSI = a.
ax_fe_sq:
    mov rdx, rsi
    jmp ax_fe_mul

; ax_fe_cswap - RDI = a, RSI = b, EDX = swap flag (0/1).
ax_fe_cswap:
    neg rdx
    mov r8, rdx
    mov rax, [rdi]
    mov rcx, [rsi]
    xor rax, rcx
    and rax, r8
    xor [rdi], rax
    xor [rsi], rax
    mov rax, [rdi + 8]
    mov rcx, [rsi + 8]
    xor rax, rcx
    and rax, r8
    xor [rdi + 8], rax
    xor [rsi + 8], rax
    mov rax, [rdi + 16]
    mov rcx, [rsi + 16]
    xor rax, rcx
    and rax, r8
    xor [rdi + 16], rax
    xor [rsi + 16], rax
    mov rax, [rdi + 24]
    mov rcx, [rsi + 24]
    xor rax, rcx
    and rax, r8
    xor [rdi + 24], rax
    xor [rsi + 24], rax
    ret

; ax_fe_invert - RDI = out, RSI = a.  out = a^(p-2) (constant time).
ax_fe_invert:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 48
    mov rbx, rsi
    mov r12, rdi
    mov qword [rsp], 1
    mov qword [rsp + 8], 0
    mov qword [rsp + 16], 0
    mov qword [rsp + 24], 0
    mov r14d, 254
.loop:
    mov rdi, rsp
    mov rsi, rsp
    call ax_fe_sq
    bt qword [ax_fe_invexp], r14
    jnc .skip
    mov rdi, rsp
    mov rsi, rsp
    mov rdx, rbx
    call ax_fe_mul
.skip:
    dec r14
    jns .loop
    mov rax, [rsp]
    mov [r12], rax
    mov rax, [rsp + 8]
    mov [r12 + 8], rax
    mov rax, [rsp + 16]
    mov [r12 + 16], rax
    mov rax, [rsp + 24]
    mov [r12 + 24], rax
    add rsp, 48
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_fe_frombytes - RDI = out, RSI = 32-byte little-endian input.
ax_fe_frombytes:
    mov r8, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    btr r11, 63
    mov rax, r8
    mov rcx, r9
    mov rdx, r10
    mov rsi, r11
    sub rax, [ax_fe_p]
    sbb rcx, [ax_fe_p + 8]
    sbb rdx, [ax_fe_p + 16]
    sbb rsi, [ax_fe_p + 24]
    cmovc rax, r8
    cmovc rcx, r9
    cmovc rdx, r10
    cmovc rsi, r11
    mov [rdi], rax
    mov [rdi + 8], rcx
    mov [rdi + 16], rdx
    mov [rdi + 24], rsi
    ret

; ax_fe_tobytes - RDI = out32, RSI = reduced field element.
ax_fe_tobytes:
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 8]
    mov [rdi + 8], rax
    mov rax, [rsi + 16]
    mov [rdi + 16], rax
    mov rax, [rsi + 24]
    mov [rdi + 24], rax
    ret

; ax_x25519_ladder - RDI = out32, RSI = scalar32, RDX = u32.
; Implements RFC 7748 section 5 with a constant-time Montgomery ladder.
ax_x25519_ladder:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 520
    mov r12, rdi
    mov r13, rdx
    ; clamped scalar copy at [rsp+480]
    mov rax, [rsi]
    mov [rsp + 480], rax
    mov rax, [rsi + 8]
    mov [rsp + 488], rax
    mov rax, [rsi + 16]
    mov [rsp + 496], rax
    mov rax, [rsi + 24]
    mov [rsp + 504], rax
    and byte [rsp + 480], 248
    and byte [rsp + 511], 127
    or byte [rsp + 511], 64
    ; x1 = u
    lea rdi, [rsp + 0]
    mov rsi, r13
    call ax_fe_frombytes
    ; x2 = 1, z2 = 0, x3 = x1, z3 = 1
    mov qword [rsp + 32], 1
    mov qword [rsp + 40], 0
    mov qword [rsp + 48], 0
    mov qword [rsp + 56], 0
    mov qword [rsp + 64], 0
    mov qword [rsp + 72], 0
    mov qword [rsp + 80], 0
    mov qword [rsp + 88], 0
    mov rax, [rsp + 0]
    mov [rsp + 96], rax
    mov rax, [rsp + 8]
    mov [rsp + 104], rax
    mov rax, [rsp + 16]
    mov [rsp + 112], rax
    mov rax, [rsp + 24]
    mov [rsp + 120], rax
    mov qword [rsp + 128], 1
    mov qword [rsp + 136], 0
    mov qword [rsp + 144], 0
    mov qword [rsp + 152], 0
    xor r14d, r14d              ; swap
    mov r15d, 254               ; bit index
.bitloop:
    xor eax, eax
    bt qword [rsp + 480], r15
    setc al
    mov r8d, eax                ; kt
    mov ebx, r14d
    xor ebx, eax                ; swap ^= kt
    lea rdi, [rsp + 32]
    lea rsi, [rsp + 96]
    push r8
    mov edx, ebx
    call ax_fe_cswap
    lea rdi, [rsp + 72]         ; z2; stack shifted by push
    lea rsi, [rsp + 136]        ; z3
    mov edx, ebx
    call ax_fe_cswap
    pop r8
    mov r14d, r8d
    ; A = x2+z2
    lea rdi, [rsp + 160]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 64]
    call ax_fe_add
    ; AA = A^2
    lea rdi, [rsp + 192]
    lea rsi, [rsp + 160]
    call ax_fe_sq
    ; B = x2-z2
    lea rdi, [rsp + 224]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 64]
    call ax_fe_sub
    ; BB = B^2
    lea rdi, [rsp + 256]
    lea rsi, [rsp + 224]
    call ax_fe_sq
    ; E = AA-BB
    lea rdi, [rsp + 288]
    lea rsi, [rsp + 192]
    lea rdx, [rsp + 256]
    call ax_fe_sub
    ; C = x3+z3
    lea rdi, [rsp + 320]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 128]
    call ax_fe_add
    ; D = x3-z3
    lea rdi, [rsp + 352]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 128]
    call ax_fe_sub
    ; DA = D*A
    lea rdi, [rsp + 384]
    lea rsi, [rsp + 352]
    lea rdx, [rsp + 160]
    call ax_fe_mul
    ; CB = C*B
    lea rdi, [rsp + 416]
    lea rsi, [rsp + 320]
    lea rdx, [rsp + 224]
    call ax_fe_mul
    ; x3 = (DA+CB)^2
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 384]
    lea rdx, [rsp + 416]
    call ax_fe_add
    lea rdi, [rsp + 96]
    lea rsi, [rsp + 448]
    call ax_fe_sq
    ; z3 = x1 * (DA-CB)^2
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 384]
    lea rdx, [rsp + 416]
    call ax_fe_sub
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 448]
    call ax_fe_sq
    lea rdi, [rsp + 128]
    lea rsi, [rsp + 0]
    lea rdx, [rsp + 448]
    call ax_fe_mul
    ; x2 = AA*BB
    lea rdi, [rsp + 32]
    lea rsi, [rsp + 192]
    lea rdx, [rsp + 256]
    call ax_fe_mul
    ; z2 = E*(AA + 121665*E)
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 288]
    lea rdx, [ax_fe_121665]
    call ax_fe_mul
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 448]
    lea rdx, [rsp + 192]
    call ax_fe_add
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 288]
    lea rdx, [rsp + 448]
    call ax_fe_mul
    dec r15d
    jns .bitloop
    ; final swap
    lea rdi, [rsp + 32]
    lea rsi, [rsp + 96]
    mov edx, r14d
    call ax_fe_cswap
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 128]
    mov edx, r14d
    call ax_fe_cswap
    ; out = x2 * z2^(p-2)
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 64]
    call ax_fe_invert
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 448]
    call ax_fe_mul
    mov rdi, r12
    lea rsi, [rsp + 448]
    call ax_fe_tobytes
    add rsp, 520
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; x25519_scalarmult - RFC 7748 X25519 scalar multiplication.
; in:  RDI = out32, RSI = scalar32, RDX = u32
; out: EAX = 0; 1 if any pointer is NULL
; The scalar is clamped internally; u's high bit is masked.
x25519_scalarmult:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    jmp ax_x25519_ladder
.err:
    mov eax, 1
    ret

; x25519_keypair - clamp caller-supplied 32-byte randomness and derive the
; public key.  The clamped scalar is stored back into priv32, so callers can
; use the same buffer with x25519_scalarmult later.
; in:  RDI = priv32 (random on entry, clamped scalar on exit), RSI = pub32
; out: EAX = 0; 1 if any pointer is NULL
x25519_keypair:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    and byte [rbx], 248
    and byte [rbx + 31], 127
    or byte [rbx + 31], 64
    mov rdi, r12
    mov rsi, rbx
    lea rdx, [ax_x25519_base]
    call ax_x25519_ladder
    pop r12
    pop rbx
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; ------------------------------------------------------------- constants ---
section '.rodata' align 16

ax_blake2b_iv:
    dq 0x6a09e667f3bcc908,0xbb67ae8584caa73b,0x3c6ef372fe94f82b,0xa54ff53a5f1d36f1
    dq 0x510e527fade682d1,0x9b05688c2b3e6c1f,0x1f83d9abfb41bd6b,0x5be0cd19137e2179

ax_blake2b_sigma:
    db 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
    db 14,10,4,8,9,15,13,6,1,12,0,2,11,7,5,3
    db 11,8,12,0,5,2,15,13,10,14,3,6,7,1,9,4
    db 7,9,3,1,13,12,11,14,2,6,5,10,4,0,15,8
    db 9,0,5,7,2,4,10,15,14,1,11,12,6,8,3,13
    db 2,12,6,10,0,11,8,3,4,13,7,5,15,14,1,9
    db 12,5,1,15,14,13,4,10,0,7,6,3,9,2,8,11
    db 13,11,7,14,12,1,3,9,5,0,15,4,8,6,2,10
    db 6,15,14,9,11,3,0,8,12,2,13,7,1,4,10,5
    db 10,2,8,4,7,6,1,5,15,11,9,14,3,12,13,0
    db 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
    db 14,10,4,8,9,15,13,6,1,12,0,2,11,7,5,3

ax_fe_p:
    dq 0xffffffffffffffed,0xffffffffffffffff,0xffffffffffffffff,0x7fffffffffffffff

ax_fe_invexp:
    dq 0xffffffffffffffeb,0xffffffffffffffff,0xffffffffffffffff,0x7fffffffffffffff

ax_fe_121665:
    dq 121665,0,0,0

ax_x25519_base:
    db 9
    times 31 db 0

section '.text' executable

if defined BOOT_DIAGNOSTICS
; ------------------------------------------------------------ self-test ---
crypto_asym_self_test:
    push rbx
    push r12
    sub rsp, 800
    ; SHA-256("abc")
    lea rdi, [ax_kat_abc]
    mov esi, 3
    mov rdx, rsp
    call ax_sha256
    lea rsi, [ax_kat_sha256_abc]
    mov rdi, rsp
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .fail1
    ; SHA-512("abc")
    lea rdi, [ax_kat_abc]
    mov esi, 3
    mov rdx, rsp
    call ax_sha512
    lea rsi, [ax_kat_sha512_abc]
    mov rdi, rsp
    mov edx, 64
    call ax_memcmp
    test eax, eax
    jnz .fail2
    ; BLAKE2b-512("abc")
    lea rdi, [ax_kat_abc]
    mov esi, 3
    mov rdx, rsp
    mov ecx, 64
    call ax_blake2b
    lea rsi, [ax_kat_blake2b_abc]
    mov rdi, rsp
    mov edx, 64
    call ax_memcmp
    test eax, eax
    jnz .fail3
    ; BLAKE2b-256("abc")
    lea rdi, [ax_kat_abc]
    mov esi, 3
    mov rdx, rsp
    mov ecx, 32
    call ax_blake2b
    lea rsi, [ax_kat_blake2b256_abc]
    mov rdi, rsp
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .fail4
    ; SHA3-256("abc")
    lea rdi, [ax_kat_abc]
    mov esi, 3
    mov rdx, rsp
    call sha3_256
    lea rsi, [ax_kat_sha3_256_abc]
    mov rdi, rsp
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .fail5
    ; SHA3-512("abc")
    lea rdi, [ax_kat_abc]
    mov esi, 3
    mov rdx, rsp
    call sha3_512
    lea rsi, [ax_kat_sha3_512_abc]
    mov rdi, rsp
    mov edx, 64
    call ax_memcmp
    test eax, eax
    jnz .fail6
    ; SHAKE128("abc", 32)
    mov rdi, rsp
    mov esi, 32
    lea rdx, [ax_kat_abc]
    mov ecx, 3
    call shake128
    lea rsi, [ax_kat_shake128_abc]
    mov rdi, rsp
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .fail7
    ; SHAKE256("abc", 32)
    mov rdi, rsp
    mov esi, 32
    lea rdx, [ax_kat_abc]
    mov ecx, 3
    call shake256
    lea rsi, [ax_kat_shake256_abc]
    mov rdi, rsp
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .fail8
    ; X25519 RFC 7748 5.2
    mov rdi, rsp
    lea rsi, [ax_kat_x_k]
    lea rdx, [ax_kat_x_u]
    call x25519_scalarmult
    lea rsi, [ax_kat_x_out]
    mov rdi, rsp
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .fail9
    ; X25519 base multiplication (keypair) RFC 7748 6.1 Alice
    lea rdi, [rsp]
    lea rsi, [ax_kat_x_alice]
    mov ecx, 4
    rep movsq
    lea rdi, [rsp]
    lea rsi, [rsp + 128]
    call x25519_keypair
    lea rsi, [ax_kat_x_alice_pub]
    lea rdi, [rsp + 128]
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .fail10
    ; P-256 base multiplication, RFC 6979 A.2.5 key pair; d = 0 is rejected
    lea rdi, [ax_kat_p256_d]
    mov rsi, rsp
    call p256_keypair
    test eax, eax
    jnz .fail11
    mov rdi, rsp
    lea rsi, [ax_kat_p256_q]
    mov edx, 64
    call ax_memcmp
    test eax, eax
    jnz .fail11
    lea rdi, [rsp + 128]
    xor eax, eax
    mov ecx, 4
    rep stosq
    lea rdi, [rsp + 128]
    mov rsi, rsp
    call p256_keypair
    test eax, eax
    jz .fail11
    xor eax, eax
    jmp .done
.fail1:
    mov eax, 1
    jmp .done
.fail2:
    mov eax, 2
    jmp .done
.fail3:
    mov eax, 3
    jmp .done
.fail4:
    mov eax, 4
    jmp .done
.fail5:
    mov eax, 5
    jmp .done
.fail6:
    mov eax, 6
    jmp .done
.fail7:
    mov eax, 7
    jmp .done
.fail8:
    mov eax, 8
    jmp .done
.fail9:
    mov eax, 9
    jmp .done
.fail10:
    mov eax, 10
    jmp .done
.fail11:
    mov eax, 11
.done:
    add rsp, 800
    pop r12
    pop rbx
    ret
end if

; ax_memcmp - RDI = a, RSI = b, EDX = len.  EAX = 0 equal, 1 different.
ax_memcmp:
    xor ecx, ecx
    xor eax, eax
.loop:
    cmp ecx, edx
    jae .done
    mov r8b, [rdi + rcx]
    xor r8b, [rsi + rcx]
    or al, r8b
    inc ecx
    jmp .loop
.done:
    test al, al
    setnz al
    movzx eax, al
    ret

if defined BOOT_DIAGNOSTICS
section '.rodata' align 16

ax_kat_abc:
    db 'abc'
ax_kat_sha256_abc:
    db 0xba,0x78,0x16,0xbf,0x8f,0x01,0xcf,0xea,0x41,0x41,0x40,0xde,0x5d,0xae,0x22,0x23
    db 0xb0,0x03,0x61,0xa3,0x96,0x17,0x7a,0x9c,0xb4,0x10,0xff,0x61,0xf2,0x00,0x15,0xad
ax_kat_sha512_abc:
    db 0xdd,0xaf,0x35,0xa1,0x93,0x61,0x7a,0xba,0xcc,0x41,0x73,0x49,0xae,0x20,0x41,0x31
    db 0x12,0xe6,0xfa,0x4e,0x89,0xa9,0x7e,0xa2,0x0a,0x9e,0xee,0xe6,0x4b,0x55,0xd3,0x9a
    db 0x21,0x92,0x99,0x2a,0x27,0x4f,0xc1,0xa8,0x36,0xba,0x3c,0x23,0xa3,0xfe,0xeb,0xbd
    db 0x45,0x4d,0x44,0x23,0x64,0x3c,0xe8,0x0e,0x2a,0x9a,0xc9,0x4f,0xa5,0x4c,0xa4,0x9f
ax_kat_blake2b_abc:
    db 0xba,0x80,0xa5,0x3f,0x98,0x1c,0x4d,0x0d,0x6a,0x27,0x97,0xb6,0x9f,0x12,0xf6,0xe9
    db 0x4c,0x21,0x2f,0x14,0x68,0x5a,0xc4,0xb7,0x4b,0x12,0xbb,0x6f,0xdb,0xff,0xa2,0xd1
    db 0x7d,0x87,0xc5,0x39,0x2a,0xab,0x79,0x2d,0xc2,0x52,0xd5,0xde,0x45,0x33,0xcc,0x95
    db 0x18,0xd3,0x8a,0xa8,0xdb,0xf1,0x92,0x5a,0xb9,0x23,0x86,0xed,0xd4,0x00,0x99,0x23
ax_kat_blake2b256_abc:
    db 0xbd,0xdd,0x81,0x3c,0x63,0x42,0x39,0x72,0x31,0x71,0xef,0x3f,0xee,0x98,0x57,0x9b
    db 0x94,0x96,0x4e,0x3b,0xb1,0xcb,0x3e,0x42,0x72,0x62,0xc8,0xc0,0x68,0xd5,0x23,0x19
ax_kat_sha3_256_abc:
    db 0x3a,0x98,0x5d,0xa7,0x4f,0xe2,0x25,0xb2,0x04,0x5c,0x17,0x2d,0x6b,0xd3,0x90,0xbd
    db 0x85,0x5f,0x08,0x6e,0x3e,0x9d,0x52,0x5b,0x46,0xbf,0xe2,0x45,0x11,0x43,0x15,0x32
ax_kat_sha3_512_abc:
    db 0xb7,0x51,0x85,0x0b,0x1a,0x57,0x16,0x8a,0x56,0x93,0xcd,0x92,0x4b,0x6b,0x09,0x6e
    db 0x08,0xf6,0x21,0x82,0x74,0x44,0xf7,0x0d,0x88,0x4f,0x5d,0x02,0x40,0xd2,0x71,0x2e
    db 0x10,0xe1,0x16,0xe9,0x19,0x2a,0xf3,0xc9,0x1a,0x7e,0xc5,0x76,0x47,0xe3,0x93,0x40
    db 0x57,0x34,0x0b,0x4c,0xf4,0x08,0xd5,0xa5,0x65,0x92,0xf8,0x27,0x4e,0xec,0x53,0xf0
ax_kat_shake128_abc:
    db 0x58,0x81,0x09,0x2d,0xd8,0x18,0xbf,0x5c,0xf8,0xa3,0xdd,0xb7,0x93,0xfb,0xcb,0xa7
    db 0x40,0x97,0xd5,0xc5,0x26,0xa6,0xd3,0x5f,0x97,0xb8,0x33,0x51,0x94,0x0f,0x2c,0xc8
ax_kat_shake256_abc:
    db 0x48,0x33,0x66,0x60,0x13,0x60,0xa8,0x77,0x1c,0x68,0x63,0x08,0x0c,0xc4,0x11,0x4d
    db 0x8d,0xb4,0x45,0x30,0xf8,0xf1,0xe1,0xee,0x4f,0x94,0xea,0x37,0xe7,0x8b,0x57,0x39
ax_kat_x_k:
    db 0xa5,0x46,0xe3,0x6b,0xf0,0x52,0x7c,0x9d,0x3b,0x16,0x15,0x4b,0x82,0x46,0x5e,0xdd
    db 0x62,0x14,0x4c,0x0a,0xc1,0xfc,0x5a,0x18,0x50,0x6a,0x22,0x44,0xba,0x44,0x9a,0xc4
ax_kat_x_u:
    db 0xe6,0xdb,0x68,0x67,0x58,0x30,0x30,0xdb,0x35,0x94,0xc1,0xa4,0x24,0xb1,0x5f,0x7c
    db 0x72,0x66,0x24,0xec,0x26,0xb3,0x35,0x3b,0x10,0xa9,0x03,0xa6,0xd0,0xab,0x1c,0x4c
ax_kat_x_out:
    db 0xc3,0xda,0x55,0x37,0x9d,0xe9,0xc6,0x90,0x8e,0x94,0xea,0x4d,0xf2,0x8d,0x08,0x4f
    db 0x32,0xec,0xcf,0x03,0x49,0x1c,0x71,0xf7,0x54,0xb4,0x07,0x55,0x77,0xa2,0x85,0x52
ax_kat_x_alice:
    db 0x77,0x07,0x6d,0x0a,0x73,0x18,0xa5,0x7d,0x3c,0x16,0xc1,0x72,0x51,0xb2,0x66,0x45
    db 0xdf,0x4c,0x2f,0x87,0xeb,0xc0,0x99,0x2a,0xb1,0x77,0xfb,0xa5,0x1d,0xb9,0x2c,0x2a
ax_kat_x_alice_pub:
    db 0x85,0x20,0xf0,0x09,0x89,0x30,0xa7,0x54,0x74,0x8b,0x7d,0xdc,0xb4,0x3e,0xf7,0x5a
    db 0x0d,0xbf,0x3a,0x0d,0x26,0x38,0x1a,0xf4,0xeb,0xa4,0xa9,0x8e,0xaa,0x9b,0x4e,0x6a
ax_kat_p256_d:
    db 0xc9,0xaf,0xa9,0xd8,0x45,0xba,0x75,0x16,0x6b,0x5c,0x21,0x57,0x67,0xb1,0xd6,0x93
    db 0x4e,0x50,0xc3,0xdb,0x36,0xe8,0x9b,0x12,0x7b,0x8a,0x62,0x2b,0x12,0x0f,0x67,0x21
ax_kat_p256_q:
    db 0x60,0xfe,0xd4,0xba,0x25,0x5a,0x9d,0x31,0xc9,0x61,0xeb,0x74,0xc6,0x35,0x6d,0x68
    db 0xc0,0x49,0xb8,0x92,0x3b,0x61,0xfa,0x6c,0xe6,0x69,0x62,0x2e,0x60,0xf2,0x9f,0xb6
    db 0x79,0x03,0xfe,0x10,0x08,0xb8,0xbc,0x99,0xa4,0x1a,0xe9,0xe9,0x56,0x28,0xbc,0x64
    db 0xf2,0xf1,0xb2,0x0c,0x2d,0x7e,0x9f,0x51,0x77,0xa3,0xc2,0x94,0xd4,0x46,0x22,0x99
end if

; ------------------------------------------- 256-bit Montgomery arithmetic ---
; Generic arithmetic modulo an odd 256-bit modulus.  Context layout:
;   M[4] @0, R2[4] @32, N0INV @64, INVEXP[4] @72, ONEMONT[4] @104, size 136.
; All operands are little-endian 4-limb arrays strictly below M.  ONEMONT is
; R mod M with R = 2^256; it doubles as 2^256 mod M for hash reduction.
M256_M      = 0
M256_R2     = 32
M256_N0INV  = 64
M256_INVEXP = 72
M256_ONE    = 104
M256_SIZE   = 136

section '.text' executable

; ax_m256_mont_mul - RDI = ctx, RSI = a, RDX = b, RCX = out.
; out = a*b*R^-1 mod M (CIOS, constant time in the operands).
ax_m256_mont_mul:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov [rsp + 48], rcx
    xor eax, eax
    mov [rsp + 0], rax
    mov [rsp + 8], rax
    mov [rsp + 16], rax
    mov [rsp + 24], rax
    mov [rsp + 32], rax
    mov [rsp + 40], rax
    xor r13d, r13d
.outer:
    mov r11, [r12 + r13*8]
    xor r14d, r14d
    xor r15d, r15d
.inner:
    mov rax, [rbp + r14*8]
    mul r11
    add rax, [rsp + r14*8]
    adc rdx, 0
    add rax, r15
    adc rdx, 0
    mov [rsp + r14*8], rax
    mov r15, rdx
    inc r14
    cmp r14, 4
    jb .inner
    mov rax, [rsp + 32]
    add rax, r15
    mov [rsp + 32], rax
    mov qword [rsp + 40], 0
    adc qword [rsp + 40], 0
    mov rax, [rsp]
    mul qword [rbx + M256_N0INV]
    mov r10, rax                ; m
    mov rax, r10
    mul qword [rbx]
    add rax, [rsp]
    adc rdx, 0
    mov r15, rdx
    mov r14d, 1
.red:
    mov rax, r10
    mul qword [rbx + r14*8]
    add rax, [rsp + r14*8]
    adc rdx, 0
    add rax, r15
    adc rdx, 0
    mov [rsp + r14*8 - 8], rax
    mov r15, rdx
    inc r14
    cmp r14, 4
    jb .red
    mov rax, [rsp + 32]
    add rax, r15
    mov [rsp + 24], rax
    setc r15b
    movzx r15d, r15b
    mov rax, [rsp + 40]
    add rax, r15
    mov [rsp + 32], rax
    inc r13
    cmp r13, 4
    jb .outer
    mov r8, [rsp + 0]
    mov r9, [rsp + 8]
    mov r10, [rsp + 16]
    mov r11, [rsp + 24]
    mov rax, r8
    mov rcx, r9
    mov rdx, r10
    mov rsi, r11
    sub rax, [rbx]
    sbb rcx, [rbx + 8]
    sbb rdx, [rbx + 16]
    sbb rsi, [rbx + 24]
    sbb r12, r12
    mov rdi, [rsp + 32]
    test rdi, rdi
    setnz r13b
    mov rdi, r12
    not rdi
    and edi, 1
    or r13b, dil
    test r13b, r13b
    cmovne r8, rax
    cmovne r9, rcx
    cmovne r10, rdx
    cmovne r11, rsi
    mov rdi, [rsp + 48]
    mov [rdi], r8
    mov [rdi + 8], r9
    mov [rdi + 16], r10
    mov [rdi + 24], r11
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_m256_add - RDI = ctx, RSI = a, RDX = b, RCX = out.
ax_m256_add:
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rcx
    mov r8, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    xor r13d, r13d
    add r8, [rdx]
    adc r9, [rdx + 8]
    adc r10, [rdx + 16]
    adc r11, [rdx + 24]
    adc r13, 0
    mov rax, r8
    mov rcx, r9
    mov rdx, r10
    mov rsi, r11
    sub rax, [rbx]
    sbb rcx, [rbx + 8]
    sbb rdx, [rbx + 16]
    sbb rsi, [rbx + 24]
    sbb r14, r14
    mov rdi, r14
    not rdi
    and edi, 1
    or r13, rdi
    test r13, r13
    cmovne r8, rax
    cmovne r9, rcx
    cmovne r10, rdx
    cmovne r11, rsi
    mov [r12], r8
    mov [r12 + 8], r9
    mov [r12 + 16], r10
    mov [r12 + 24], r11
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_m256_sub - RDI = ctx, RSI = a, RDX = b, RCX = out.
ax_m256_sub:
    push rbx
    mov rbx, rcx
    mov r8, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    sub r8, [rdx]
    sbb r9, [rdx + 8]
    sbb r10, [rdx + 16]
    sbb r11, [rdx + 24]
    sbb rdx, rdx
    mov rax, [rdi]
    and rax, rdx
    mov rcx, [rdi + 8]
    and rcx, rdx
    mov rsi, [rdi + 16]
    and rsi, rdx
    and rdx, [rdi + 24]
    add r8, rax
    adc r9, rcx
    adc r10, rsi
    adc r11, rdx
    mov [rbx], r8
    mov [rbx + 8], r9
    mov [rbx + 16], r10
    mov [rbx + 24], r11
    pop rbx
    ret

; ax_m256_select - RDI = out, RSI = a, RDX = b, ECX = mask (0 => b, -1 => a).
ax_m256_select:
    movsxd r8, ecx
    mov rax, [rsi]
    xor rax, [rdx]
    and rax, r8
    xor rax, [rdx]
    mov [rdi], rax
    mov rax, [rsi + 8]
    xor rax, [rdx + 8]
    and rax, r8
    xor rax, [rdx + 8]
    mov [rdi + 8], rax
    mov rax, [rsi + 16]
    xor rax, [rdx + 16]
    and rax, r8
    xor rax, [rdx + 16]
    mov [rdi + 16], rax
    mov rax, [rsi + 24]
    xor rax, [rdx + 24]
    and rax, r8
    xor rax, [rdx + 24]
    mov [rdi + 24], rax
    ret

; ax_m256_pow - RDI = ctx, RSI = base (Montgomery), RDX = exponent (4 limbs),
;               RCX = out (Montgomery).
ax_m256_pow:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rax, [rbx + M256_ONE]
    mov [rsp], rax
    mov rax, [rbx + M256_ONE + 8]
    mov [rsp + 8], rax
    mov rax, [rbx + M256_ONE + 16]
    mov [rsp + 16], rax
    mov rax, [rbx + M256_ONE + 24]
    mov [rsp + 24], rax
    mov r15d, 255
.loop:
    mov rdi, rbx
    mov rsi, rsp
    mov rdx, rsp
    mov rcx, rsp
    call ax_m256_mont_mul
    bt qword [r13], r15
    jnc .skip
    mov rdi, rbx
    mov rsi, rsp
    mov rdx, r12
    mov rcx, rsp
    call ax_m256_mont_mul
.skip:
    dec r15d
    jns .loop
    mov rax, [rsp]
    mov [r14], rax
    mov rax, [rsp + 8]
    mov [r14 + 8], rax
    mov rax, [rsp + 16]
    mov [r14 + 16], rax
    mov rax, [rsp + 24]
    mov [r14 + 24], rax
    add rsp, 48
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_m256_inv - RDI = ctx, RSI = a, RDX = out (Montgomery).
ax_m256_inv:
    mov rcx, rdx
    lea rdx, [rdi + M256_INVEXP]
    jmp ax_m256_pow

; ax_m256_to_mont - RDI = ctx, RSI = a, RDX = out.
ax_m256_to_mont:
    mov rcx, rdx
    lea rdx, [rdi + M256_R2]
    jmp ax_m256_mont_mul

; ax_m256_from_mont - RDI = ctx, RSI = a, RDX = out.
ax_m256_from_mont:
    mov rcx, rdx
    lea rdx, [ax_m256_one]
    jmp ax_m256_mont_mul

; ax_m256_mulmod - RDI = ctx, RSI = a, RDX = b, RCX = out (normal domain).
ax_m256_mulmod:
    push rbx
    push r12
    push r13
    sub rsp, 64
    mov rbx, rdi
    mov r12, rcx
    mov r13, rdx
    lea rdx, [rbx + M256_R2]
    mov rcx, rsp
    call ax_m256_mont_mul
    mov rdi, rbx
    mov rsi, r13
    lea rdx, [rbx + M256_R2]
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    mov rdi, rbx
    mov rsi, rsp
    lea rdx, [rsp + 32]
    mov rcx, rsp
    call ax_m256_mont_mul
    mov rdi, rbx
    mov rsi, rsp
    lea rdx, [ax_m256_one]
    mov rcx, r12
    call ax_m256_mont_mul
    add rsp, 64
    pop r13
    pop r12
    pop rbx
    xor eax, eax
    ret

; ax_m256_reduce_wide - RDI = ctx, RSI = 256-bit value, RDX = out.
; Constant-time reduction by repeated conditional subtraction (16 rounds).
ax_m256_reduce_wide:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rdx
    mov r8, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    mov r13d, 16
.loop:
    mov rax, r8
    mov rcx, r9
    mov rdx, r10
    mov rsi, r11
    sub rax, [rbx]
    sbb rcx, [rbx + 8]
    sbb rdx, [rbx + 16]
    sbb rsi, [rbx + 24]
    cmovc rax, r8
    cmovc rcx, r9
    cmovc rdx, r10
    cmovc rsi, r11
    mov r8, rax
    mov r9, rcx
    mov r10, rdx
    mov r11, rsi
    dec r13d
    jnz .loop
    mov [r12], r8
    mov [r12 + 8], r9
    mov [r12 + 16], r10
    mov [r12 + 24], r11
    pop r13
    pop r12
    pop rbx
    ret

; ax_m256_reduce512 - RDI = ctx, RSI = 8-limb value, RDX = out.
; h mod M = (h_low mod M) + (h_high mod M) * (2^256 mod M), all mod M.
ax_m256_reduce512:
    push rbx
    push r12
    push r13
    sub rsp, 96
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    lea rsi, [r12 + 32]
    mov rdx, rsp
    call ax_m256_reduce_wide
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rsp + 32]
    call ax_m256_reduce_wide
    mov rdi, rbx
    mov rsi, rsp
    lea rdx, [rbx + M256_ONE]
    lea rcx, [rsp + 64]
    call ax_m256_mulmod
    mov rdi, rbx
    lea rsi, [rsp + 64]
    lea rdx, [rsp + 32]
    mov rcx, r13
    call ax_m256_add
    add rsp, 96
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------ fixed 256-bit moduli and Ed25519 data ---
section '.rodata' align 16

ax_m256_one:
    dq 0x0000000000000001, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000

ax_ed_ctx_p:
    dq 0xffffffffffffffed, 0xffffffffffffffff, 0xffffffffffffffff, 0x7fffffffffffffff
    dq 0x00000000000005a4, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000
    dq 0x86bca1af286bca1b
    dq 0xffffffffffffffeb, 0xffffffffffffffff, 0xffffffffffffffff, 0x7fffffffffffffff
    dq 0x0000000000000026, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000

ax_ed_ctx_L:
    dq 0x5812631a5cf5d3ed, 0x14def9dea2f79cd6, 0x0000000000000000, 0x1000000000000000
    dq 0xa40611e3449c0f01, 0xd00e1ba768859347, 0xceec73d217f5be65, 0x0399411b7c309a3d
    dq 0xd2b51da312547e1b
    dq 0x5812631a5cf5d3eb, 0x14def9dea2f79cd6, 0x0000000000000000, 0x1000000000000000
    dq 0xd6ec31748d98951d, 0xc6ef5bf4737dcf70, 0xfffffffffffffffe, 0x0fffffffffffffff

ax_ed_p:
    dq 0xffffffffffffffed, 0xffffffffffffffff, 0xffffffffffffffff, 0x7fffffffffffffff
ax_ed_L:
    dq 0x5812631a5cf5d3ed, 0x14def9dea2f79cd6, 0x0000000000000000, 0x1000000000000000
ax_ed_d_mont:
    dq 0x80ed8bfedf47e9fa, 0x10a18777afc62973, 0xe5939207bc188690, 0x2c822b5a729fc526
ax_ed_d2_mont:
    dq 0x01db17fdbe8fd3f4, 0x21430eef5f8c52e7, 0xcb27240f78310d20, 0x590456b4e53f8a4d
ax_ed_bx_mont:
    dq 0xe2cabc553f9da287, 0x9ca598562396e489, 0x9879936bade4b5b7, 0x759e23707e6077d0
ax_ed_by_mont:
    dq 0x333333333333334a, 0x3333333333333333, 0x3333333333333333, 0x3333333333333333
ax_ed_bt_mont:
    dq 0x4f0896aa994ae86c, 0xe3b7ad11b612506e, 0x46c7a922f183c492, 0x5e181c59feb3930d
ax_ed_one_mont:
    dq 0x0000000000000026, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000
ax_ed_two_mont:
    dq 0x000000000000004c, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000
ax_ed_sqrtm1_mont:
    dq 0x3b5807d4fe2bdb04, 0x03f590fdb51be9ed, 0x6d6e16bf336202d1, 0x75776b0bd6c71ba8
ax_ed_zero:
    dq 0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000
ax_ed_sqrtexp2:
    dq 0xfffffffffffffffd, 0xffffffffffffffff, 0xffffffffffffffff, 0x0fffffffffffffff
ax_ed_base:
    dq 0xe2cabc553f9da287, 0x9ca598562396e489, 0x9879936bade4b5b7, 0x759e23707e6077d0
    dq 0x333333333333334a, 0x3333333333333333, 0x3333333333333333, 0x3333333333333333
    dq 0x0000000000000026, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000
    dq 0x4f0896aa994ae86c, 0xe3b7ad11b612506e, 0x46c7a922f183c492, 0x5e181c59feb3930d

; ------------------------------------------------------------ Ed25519 ---
; Points use extended twisted-Edwards coordinates (X:Y:Z:T), each a 4-limb
; Montgomery-form field element, 128 bytes per point.  Constants are pre-scaled
; by R = 2^256 so only ax_m256_mont_mul is needed inside point formulas.

section '.text' executable

; ax_copy32 - RDI = dst, RSI = src.
ax_copy32:
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 8]
    mov [rdi + 8], rax
    mov rax, [rsi + 16]
    mov [rdi + 16], rax
    mov rax, [rsi + 24]
    mov [rdi + 24], rax
    ret

; ax_ed_lt - RDI = a (4 limbs), RSI = b.  EAX = 1 if a < b else 0.
ax_ed_lt:
    mov rax, [rdi + 24]
    cmp rax, [rsi + 24]
    jb .lt
    ja .ge
    mov rax, [rdi + 16]
    cmp rax, [rsi + 16]
    jb .lt
    ja .ge
    mov rax, [rdi + 8]
    cmp rax, [rsi + 8]
    jb .lt
    ja .ge
    mov rax, [rdi]
    cmp rax, [rsi]
    jb .lt
.ge:
    xor eax, eax
    ret
.lt:
    mov eax, 1
    ret

; ax_m256_eq - RDI = a, RSI = b.  EAX = 1 if equal.
ax_m256_eq:
    mov rax, [rdi]
    xor rax, [rsi]
    mov rcx, [rdi + 8]
    xor rcx, [rsi + 8]
    or rax, rcx
    mov rcx, [rdi + 16]
    xor rcx, [rsi + 16]
    or rax, rcx
    mov rcx, [rdi + 24]
    xor rcx, [rsi + 24]
    or rax, rcx
    test rax, rax
    setz al
    movzx eax, al
    ret

; ax_ed_padd - RDI = out, RSI = P, RDX = Q.  Adds two extended points.
ax_ed_padd:
    push rbx
    push rbp
    push r12
    sub rsp, 352
    mov rbx, rsi
    mov rbp, rdx
    mov r12, rdi
    ; t1 = Y1-X1
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbx + 32]
    mov rdx, rbx
    lea rcx, [rsp + 256]
    call ax_m256_sub
    ; t2 = Y2-X2
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbp + 32]
    mov rdx, rbp
    lea rcx, [rsp + 288]
    call ax_m256_sub
    ; A = t1*t2
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 256]
    lea rdx, [rsp + 288]
    lea rcx, [rsp + 0]
    call ax_m256_mont_mul
    ; t1 = Y1+X1, t2 = Y2+X2
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbx + 32]
    mov rdx, rbx
    lea rcx, [rsp + 256]
    call ax_m256_add
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbp + 32]
    mov rdx, rbp
    lea rcx, [rsp + 288]
    call ax_m256_add
    ; B = t1*t2
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 256]
    lea rdx, [rsp + 288]
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    ; t1 = T1*T2 ; C = t1*2d
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbx + 96]
    lea rdx, [rbp + 96]
    lea rcx, [rsp + 256]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 256]
    lea rdx, [ax_ed_d2_mont]
    lea rcx, [rsp + 64]
    call ax_m256_mont_mul
    ; t1 = Z1*Z2 ; D = t1+t1
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbx + 64]
    lea rdx, [rbp + 64]
    lea rcx, [rsp + 256]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 256]
    mov rdx, rsi
    lea rcx, [rsp + 96]
    call ax_m256_add
    ; E = B-A, F = D-C, G = D+C, H = B+A
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 128]
    call ax_m256_sub
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 64]
    lea rcx, [rsp + 160]
    call ax_m256_sub
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 64]
    lea rcx, [rsp + 192]
    call ax_m256_add
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 224]
    call ax_m256_add
    ; X3 = E*F
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 160]
    lea rcx, [rsp + 256]
    call ax_m256_mont_mul
    ; T3 = E*H
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 224]
    lea rcx, [rsp + 288]
    call ax_m256_mont_mul
    ; Y3 = G*H
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 192]
    lea rdx, [rsp + 224]
    lea rcx, [rsp + 0]
    call ax_m256_mont_mul
    ; Z3 = F*G
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 160]
    lea rdx, [rsp + 192]
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    mov rdi, r12
    lea rsi, [rsp + 256]
    call ax_copy32
    lea rdi, [r12 + 32]
    lea rsi, [rsp + 0]
    call ax_copy32
    lea rdi, [r12 + 64]
    lea rsi, [rsp + 32]
    call ax_copy32
    lea rdi, [r12 + 96]
    lea rsi, [rsp + 288]
    call ax_copy32
    add rsp, 352
    pop r12
    pop rbp
    pop rbx
    ret

; ax_ed_pdbl - RDI = out, RSI = P.  Doubles an extended point.
ax_ed_pdbl:
    push rbx
    push r12
    sub rsp, 352
    mov rbx, rsi
    mov r12, rdi
    ; A = X^2
    lea rdi, [ax_ed_ctx_p]
    mov rsi, rbx
    mov rdx, rbx
    lea rcx, [rsp + 0]
    call ax_m256_mont_mul
    ; B = Y^2
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbx + 32]
    mov rdx, rsi
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    ; t = Z^2 ; C = t+t
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rbx + 64]
    mov rdx, rsi
    lea rcx, [rsp + 256]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 256]
    mov rdx, rsi
    lea rcx, [rsp + 64]
    call ax_m256_add
    ; D = 0-A
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [ax_ed_zero]
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 96]
    call ax_m256_sub
    ; t = (X+Y)^2
    lea rdi, [ax_ed_ctx_p]
    mov rsi, rbx
    lea rdx, [rbx + 32]
    lea rcx, [rsp + 256]
    call ax_m256_add
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 256]
    mov rdx, rsi
    lea rcx, [rsp + 256]
    call ax_m256_mont_mul
    ; E = t - A - B
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 256]
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 128]
    call ax_m256_sub
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 128]
    call ax_m256_sub
    ; G = D+B, F = G-C, H = D-B
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 192]
    call ax_m256_add
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 192]
    lea rdx, [rsp + 64]
    lea rcx, [rsp + 160]
    call ax_m256_sub
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 224]
    call ax_m256_sub
    ; X3 = E*F, Y3 = G*H, Z3 = F*G, T3 = E*H
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 160]
    lea rcx, [rsp + 256]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 224]
    lea rcx, [rsp + 288]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 192]
    lea rdx, [rsp + 224]
    lea rcx, [rsp + 0]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 160]
    lea rdx, [rsp + 192]
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    mov rdi, r12
    lea rsi, [rsp + 256]
    call ax_copy32
    lea rdi, [r12 + 32]
    lea rsi, [rsp + 0]
    call ax_copy32
    lea rdi, [r12 + 64]
    lea rsi, [rsp + 32]
    call ax_copy32
    lea rdi, [r12 + 96]
    lea rsi, [rsp + 288]
    call ax_copy32
    add rsp, 352
    pop r12
    pop rbx
    ret

; ax_ed_psel - RDI = out, RSI = a, RDX = b, ECX = mask.
ax_ed_psel:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13d, ecx
    xor r14d, r14d
.loop:
    mov eax, r14d
    shl eax, 5
    lea rdi, [rbx + rax]
    lea rsi, [rbp + rax]
    lea rdx, [r12 + rax]
    mov ecx, r13d
    push rax
    call ax_m256_select
    pop rax
    inc r14d
    cmp r14d, 4
    jb .loop
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_ed_scalarmult - RDI = out, RSI = point P, RDX = 32-byte little-endian
; scalar.  Constant-time double-and-add with branch-free point selection.
ax_ed_scalarmult:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 400
    mov r12, rdi
    mov rbp, rsi
    mov r13, rdx
    ; Pcopy at rsp+256
    lea rdi, [rsp + 256]
    mov rsi, rbp
    mov ecx, 16
    rep movsq
    ; Q = identity at rsp+0: X=0, Y=1, Z=1, T=0
    xor eax, eax
    mov [rsp + 0], rax
    mov [rsp + 8], rax
    mov [rsp + 16], rax
    mov [rsp + 24], rax
    mov rax, [ax_ed_one_mont]
    mov [rsp + 32], rax
    mov rax, [ax_ed_one_mont + 8]
    mov [rsp + 40], rax
    mov rax, [ax_ed_one_mont + 16]
    mov [rsp + 48], rax
    mov rax, [ax_ed_one_mont + 24]
    mov [rsp + 56], rax
    mov rax, [ax_ed_one_mont]
    mov [rsp + 64], rax
    mov rax, [ax_ed_one_mont + 8]
    mov [rsp + 72], rax
    mov rax, [ax_ed_one_mont + 16]
    mov [rsp + 80], rax
    mov rax, [ax_ed_one_mont + 24]
    mov [rsp + 88], rax
    xor eax, eax
    mov [rsp + 96], rax
    mov [rsp + 104], rax
    mov [rsp + 112], rax
    mov [rsp + 120], rax
    mov r14d, 255
.loop:
    mov rdi, rsp
    mov rsi, rsp
    call ax_ed_pdbl
    lea rdi, [rsp + 128]
    mov rsi, rsp
    lea rdx, [rsp + 256]
    call ax_ed_padd
    xor eax, eax
    bt qword [r13], r14
    setc al
    neg rax
    mov ecx, eax
    mov rdi, rsp
    lea rsi, [rsp + 128]
    mov rdx, rsp
    call ax_ed_psel
    dec r14d
    jns .loop
    mov rdi, r12
    mov rsi, rsp
    mov ecx, 16
    rep movsq
    add rsp, 400
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; ax_ed_encode - RDI = out32, RSI = point.  Encodes y with the sign of x.
ax_ed_encode:
    push rbx
    push r12
    sub rsp, 128
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [r12 + 64]
    lea rdx, [rsp]
    call ax_m256_inv
    lea rdi, [ax_ed_ctx_p]
    mov rsi, r12
    lea rdx, [rsp]
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [r12 + 32]
    lea rdx, [rsp]
    lea rcx, [rsp + 64]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 96]
    call ax_m256_from_mont
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 64]
    mov rdx, rbx
    call ax_m256_from_mont
    mov al, [rsp + 96]
    and al, 1
    shl al, 7
    or [rbx + 31], al
    add rsp, 128
    pop r12
    pop rbx
    ret

; ax_ed_decode - RDI = point out, RSI = 32-byte encoding.
; out: EAX = 0 on success, 1 if the encoding is not a valid curve point.
ax_ed_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 384
    mov r12, rdi
    mov r13, rsi
    mov rdi, rsp
    mov rsi, r13
    mov ecx, 4
    rep movsq
    movzx eax, byte [rsp + 31]
    shr eax, 7
    mov [rsp + 352], al
    and byte [rsp + 31], 0x7f
    mov rdi, rsp
    lea rsi, [ax_ed_p]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [ax_ed_ctx_p]
    mov rsi, rsp
    lea rdx, [rsp + 32]
    call ax_m256_to_mont
    ; y2 = yM^2
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 32]
    mov rdx, rsi
    lea rcx, [rsp + 64]
    call ax_m256_mont_mul
    ; u = y2 - 1
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 64]
    lea rdx, [ax_ed_one_mont]
    lea rcx, [rsp + 96]
    call ax_m256_sub
    ; v = d*y2 + 1
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [ax_ed_d_mont]
    lea rdx, [rsp + 64]
    lea rcx, [rsp + 128]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [ax_ed_one_mont]
    lea rcx, [rsp + 128]
    call ax_m256_add
    ; t = v^3
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    mov rdx, rsi
    lea rcx, [rsp + 160]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 160]
    lea rdx, [rsp + 128]
    lea rcx, [rsp + 160]
    call ax_m256_mont_mul
    ; x = u * v^3
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 160]
    lea rcx, [rsp + 224]
    call ax_m256_mont_mul
    ; t2 = v^7
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 160]
    mov rdx, rsi
    lea rcx, [rsp + 192]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 192]
    lea rdx, [rsp + 128]
    lea rcx, [rsp + 192]
    call ax_m256_mont_mul
    ; t2 = u * v^7
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 192]
    lea rcx, [rsp + 192]
    call ax_m256_mont_mul
    ; t = (u*v^7)^((p-5)/8)
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 192]
    lea rdx, [ax_ed_sqrtexp2]
    lea rcx, [rsp + 160]
    call ax_m256_pow
    ; x *= t
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 224]
    lea rdx, [rsp + 160]
    lea rcx, [rsp + 224]
    call ax_m256_mont_mul
    ; check v*x^2 == u
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 224]
    mov rdx, rsi
    lea rcx, [rsp + 160]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 160]
    lea rcx, [rsp + 160]
    call ax_m256_mont_mul
    lea rdi, [rsp + 160]
    lea rsi, [rsp + 96]
    call ax_m256_eq
    test eax, eax
    jnz .sqrtok
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 224]
    lea rdx, [ax_ed_sqrtm1_mont]
    lea rcx, [rsp + 224]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 224]
    mov rdx, rsi
    lea rcx, [rsp + 160]
    call ax_m256_mont_mul
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 160]
    lea rcx, [rsp + 160]
    call ax_m256_mont_mul
    lea rdi, [rsp + 160]
    lea rsi, [rsp + 96]
    call ax_m256_eq
    test eax, eax
    jz .bad
.sqrtok:
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 224]
    lea rdx, [rsp + 256]
    call ax_m256_from_mont
    mov rax, [rsp + 256]
    or rax, [rsp + 264]
    or rax, [rsp + 272]
    or rax, [rsp + 280]
    test rax, rax
    jnz .nonzero
    cmp byte [rsp + 352], 0
    jne .bad
.nonzero:
    mov al, [rsp + 256]
    and al, 1
    mov cl, [rsp + 352]
    cmp al, cl
    je .signok
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [ax_ed_zero]
    lea rdx, [rsp + 224]
    lea rcx, [rsp + 224]
    call ax_m256_sub
.signok:
    mov rdi, r12
    lea rsi, [rsp + 224]
    call ax_copy32
    lea rdi, [r12 + 32]
    lea rsi, [rsp + 32]
    call ax_copy32
    lea rdi, [r12 + 64]
    lea rsi, [ax_ed_one_mont]
    call ax_copy32
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [rsp + 224]
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 320]
    call ax_m256_mont_mul
    lea rdi, [r12 + 96]
    lea rsi, [rsp + 320]
    call ax_copy32
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 384
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ed25519_sign - deterministic Ed25519 signature (RFC 8032).
; in:  RDI = sig64 out, RSI = priv64 (seed || public), RDX = msg,
;      RCX = msglen (bounded to 2^32-1)
; out: EAX = 0, or 1 on NULL arguments / oversized message
ed25519_sign:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    mov rax, 0xffffffff
    cmp rcx, rax
    ja .err
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 592
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    ; h = SHA-512(seed)
    mov rdi, rbp
    mov esi, 32
    lea rdx, [rsp]
    call ax_sha512
    ; a = clamp(h[0..31])
    lea rdi, [rsp + 64]
    lea rsi, [rsp]
    mov ecx, 4
    rep movsq
    and byte [rsp + 64], 248
    and byte [rsp + 95], 127
    or byte [rsp + 95], 64
    ; r = SHA-512(prefix || msg)
    lea rdi, [rsp + 384]
    call ax_sha512_init
    lea rdi, [rsp + 384]
    lea rsi, [rsp + 32]
    mov edx, 32
    call ax_sha512_update
    lea rdi, [rsp + 384]
    mov rsi, r12
    mov rdx, r13
    call ax_sha512_update
    lea rdi, [rsp + 384]
    lea rsi, [rsp]
    call ax_sha512_final
    lea rdi, [ax_ed_ctx_L]
    lea rsi, [rsp]
    lea rdx, [rsp + 96]
    call ax_m256_reduce512
    ; R = r*B
    lea rdi, [rsp + 160]
    lea rsi, [ax_ed_base]
    lea rdx, [rsp + 96]
    call ax_ed_scalarmult
    lea rdi, [rsp + 288]
    lea rsi, [rsp + 160]
    call ax_ed_encode
    ; k = SHA-512(R || A || msg)
    lea rdi, [rsp + 384]
    call ax_sha512_init
    lea rdi, [rsp + 384]
    lea rsi, [rsp + 288]
    mov edx, 32
    call ax_sha512_update
    lea rdi, [rsp + 384]
    lea rsi, [rbp + 32]
    mov edx, 32
    call ax_sha512_update
    lea rdi, [rsp + 384]
    mov rsi, r12
    mov rdx, r13
    call ax_sha512_update
    lea rdi, [rsp + 384]
    lea rsi, [rsp]
    call ax_sha512_final
    lea rdi, [ax_ed_ctx_L]
    lea rsi, [rsp]
    lea rdx, [rsp + 128]
    call ax_m256_reduce512
    ; S = k*a + r mod L
    lea rdi, [ax_ed_ctx_L]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 64]
    lea rcx, [rsp]
    call ax_m256_mulmod
    lea rdi, [ax_ed_ctx_L]
    lea rsi, [rsp]
    lea rdx, [rsp + 96]
    lea rcx, [rsp + 320]
    call ax_m256_add
    mov rdi, rbx
    lea rsi, [rsp + 288]
    mov ecx, 4
    rep movsq
    lea rdi, [rbx + 32]
    lea rsi, [rsp + 320]
    mov ecx, 4
    rep movsq
    add rsp, 592
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; ed25519_verify - RFC 8032 verification, cofactorless.
; in:  RDI = pub32, RSI = msg, RDX = msglen, RCX = sig64 (R || S)
; out: EAX = 0 valid, 1 invalid (including NULL arguments)
ed25519_verify:
    test rdi, rdi
    jz .bad0
    test rcx, rcx
    jz .bad0
    test rdx, rdx
    jz .msgsize_ok
    test rsi, rsi
    jz .bad0
.msgsize_ok:
    mov rax, 0xffffffff
    cmp rdx, rax
    ja .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 1024
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov rdi, rsp
    mov rsi, rbx
    call ax_ed_decode
    test eax, eax
    jnz .bad
    lea rdi, [r13 + 32]
    lea rsi, [ax_ed_L]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [rsp + 640]
    call ax_sha512_init
    lea rdi, [rsp + 640]
    mov rsi, r13
    mov edx, 32
    call ax_sha512_update
    lea rdi, [rsp + 640]
    mov rsi, rbx
    mov edx, 32
    call ax_sha512_update
    lea rdi, [rsp + 640]
    mov rsi, rbp
    mov rdx, r12
    call ax_sha512_update
    lea rdi, [rsp + 640]
    lea rsi, [rsp + 128]
    call ax_sha512_final
    lea rdi, [ax_ed_ctx_L]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 192]
    call ax_m256_reduce512
    lea rdi, [rsp + 224]
    lea rsi, [ax_ed_base]
    lea rdx, [r13 + 32]
    call ax_ed_scalarmult
    lea rdi, [rsp + 352]
    mov rsi, rsp
    lea rdx, [rsp + 192]
    call ax_ed_scalarmult
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [ax_ed_zero]
    lea rdx, [rsp + 352]
    lea rcx, [rsp + 352]
    call ax_m256_sub
    lea rdi, [ax_ed_ctx_p]
    lea rsi, [ax_ed_zero]
    lea rdx, [rsp + 448]
    lea rcx, [rsp + 448]
    call ax_m256_sub
    lea rdi, [rsp + 480]
    lea rsi, [rsp + 224]
    lea rdx, [rsp + 352]
    call ax_ed_padd
    lea rdi, [rsp + 608]
    lea rsi, [rsp + 480]
    call ax_ed_encode
    lea rdi, [rsp + 608]
    mov rsi, r13
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 1024
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret

; --------------------------------------------------------------- P-256 ---
; Jacobian points: X, Y, Z as Montgomery-form field elements, 96 bytes.

section '.text' executable

macro P_MUL a, b, o {
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + a]
    lea rdx, [rsp + b]
    lea rcx, [rsp + o]
    call ax_m256_mont_mul
}
macro P_ADD a, b, o {
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + a]
    lea rdx, [rsp + b]
    lea rcx, [rsp + o]
    call ax_m256_add
}
macro P_SUB a, b, o {
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + a]
    lea rdx, [rsp + b]
    lea rcx, [rsp + o]
    call ax_m256_sub
}

; ax_be32_to_limbs - RDI = out limbs, RSI = big-endian 32 bytes.
ax_be32_to_limbs:
    mov r8, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    bswap r8
    bswap r9
    bswap r10
    bswap r11
    mov [rdi], r11
    mov [rdi + 8], r10
    mov [rdi + 16], r9
    mov [rdi + 24], r8
    ret

; ax_limbs_to_be32 - RDI = big-endian 32 bytes, RSI = limbs.
ax_limbs_to_be32:
    mov rax, [rsi + 24]
    bswap rax
    mov [rdi], rax
    mov rax, [rsi + 16]
    bswap rax
    mov [rdi + 8], rax
    mov rax, [rsi + 8]
    bswap rax
    mov [rdi + 16], rax
    mov rax, [rsi]
    bswap rax
    mov [rdi + 24], rax
    ret

; ax_p256_is_zero - RDI = 4 limbs.  EAX = 1 if zero.
ax_p256_is_zero:
    mov rax, [rdi]
    or rax, [rdi + 8]
    or rax, [rdi + 16]
    or rax, [rdi + 24]
    test rax, rax
    setz al
    movzx eax, al
    ret

; ax_p256_point_dbl - RDI = out, RSI = P (Jacobian).
ax_p256_point_dbl:
    push rbx
    push r12
    sub rsp, 352
    mov rbx, rsi
    mov r12, rdi
    ; delta = Z^2
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 64]
    mov rdx, rsi
    lea rcx, [rsp + 0]
    call ax_m256_mont_mul
    ; gamma = Y^2
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 32]
    mov rdx, rsi
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    ; beta = X*gamma
    lea rdi, [ax_p256_ctx_p]
    mov rsi, rbx
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 64]
    call ax_m256_mont_mul
    ; alpha = 3*(X-delta)*(X+delta)
    lea rdi, [ax_p256_ctx_p]
    mov rsi, rbx
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 128]
    call ax_m256_sub
    lea rdi, [ax_p256_ctx_p]
    mov rsi, rbx
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 160]
    call ax_m256_add
    P_MUL 128, 160, 128
    P_ADD 128, 128, 192
    P_ADD 192, 128, 96
    ; X3 = alpha^2 - 8*beta
    P_MUL 96, 96, 128
    P_ADD 64, 64, 160
    P_ADD 160, 160, 160
    P_ADD 160, 160, 160
    P_SUB 128, 160, 224
    ; Z3 = (Y+Z)^2 - gamma - delta
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 32]
    lea rdx, [rbx + 64]
    lea rcx, [rsp + 128]
    call ax_m256_add
    P_MUL 128, 128, 128
    P_SUB 128, 32, 128
    P_SUB 128, 0, 256
    ; Y3 = alpha*(4*beta - X3) - 8*gamma^2
    P_ADD 64, 64, 160
    P_ADD 160, 160, 160
    P_SUB 160, 224, 160
    P_MUL 96, 160, 160
    P_MUL 32, 32, 192
    P_ADD 192, 192, 192
    P_ADD 192, 192, 192
    P_ADD 192, 192, 192
    P_SUB 160, 192, 288
    ; copy X3, Y3, Z3
    lea rdi, [r12]
    lea rsi, [rsp + 224]
    call ax_copy32
    lea rdi, [r12 + 32]
    lea rsi, [rsp + 288]
    call ax_copy32
    lea rdi, [r12 + 64]
    lea rsi, [rsp + 256]
    call ax_copy32
    add rsp, 352
    pop r12
    pop rbx
    ret

; ax_p256_point_add - RDI = out, RSI = P, RDX = Q.  Branch-free handling of
; point doubling, inverse points and the point at infinity.
ax_p256_point_add:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 768
    mov rbx, rsi
    mov rbp, rdx
    mov r12, rdi
    ; Z1Z1, Z2Z2
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 64]
    mov rdx, rsi
    lea rcx, [rsp + 0]
    call ax_m256_mont_mul
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbp + 64]
    mov rdx, rsi
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    ; U1 = X1*Z2Z2, U2 = X2*Z1Z1
    lea rdi, [ax_p256_ctx_p]
    mov rsi, rbx
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 64]
    call ax_m256_mont_mul
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbp]
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 96]
    call ax_m256_mont_mul
    ; S1 = Y1*Z2*Z2Z2, S2 = Y2*Z1*Z1Z1
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 32]
    lea rdx, [rbp + 64]
    lea rcx, [rsp + 128]
    call ax_m256_mont_mul
    P_MUL 128, 32, 128
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbp + 32]
    lea rdx, [rbx + 64]
    lea rcx, [rsp + 160]
    call ax_m256_mont_mul
    P_MUL 160, 0, 160
    ; H = U2-U1, I = (2H)^2, J = H*I
    P_SUB 96, 64, 192
    P_ADD 192, 192, 640
    P_MUL 640, 640, 224
    P_MUL 192, 224, 256
    ; R = 2*(S2-S1), V = U1*I
    P_SUB 160, 128, 288
    P_ADD 288, 288, 288
    P_MUL 64, 224, 320
    ; X3 = R^2 - J - 2V
    P_MUL 288, 288, 352
    P_SUB 352, 256, 352
    P_ADD 320, 320, 640
    P_SUB 352, 640, 352
    ; Y3 = R*(V-X3) - 2*S1*J
    P_SUB 320, 352, 640
    P_MUL 288, 640, 640
    P_MUL 128, 256, 672
    P_ADD 672, 672, 672
    P_SUB 640, 672, 384
    ; Z3 = ((Z1+Z2)^2 - Z1Z1 - Z2Z2) * H
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 64]
    lea rdx, [rbp + 64]
    lea rcx, [rsp + 640]
    call ax_m256_add
    P_MUL 640, 640, 640
    P_SUB 640, 0, 640
    P_SUB 640, 32, 640
    P_MUL 640, 192, 416
    ; doubling fallback at 448
    lea rdi, [rsp + 448]
    mov rsi, rbx
    call ax_p256_point_dbl
    ; infinity at 544: X=1, Y=1, Z=0
    lea rdi, [rsp + 544]
    lea rsi, [ax_p256_ctx_p + M256_ONE]
    call ax_copy32
    lea rdi, [rsp + 576]
    lea rsi, [ax_p256_ctx_p + M256_ONE]
    call ax_copy32
    xor eax, eax
    mov [rsp + 608], rax
    mov [rsp + 616], rax
    mov [rsp + 624], rax
    mov [rsp + 632], rax
    ; flags
    lea rdi, [rsp + 192]
    call ax_p256_is_zero
    mov [rsp + 704], al
    lea rdi, [rsp + 128]
    lea rsi, [rsp + 160]
    call ax_m256_eq
    mov [rsp + 705], al
    lea rdi, [rbx + 64]
    call ax_p256_is_zero
    mov [rsp + 706], al
    lea rdi, [rbp + 64]
    call ax_p256_is_zero
    mov [rsp + 707], al
    ; select doubling when H == 0 && S1 == S2
    movzx eax, byte [rsp + 704]
    movzx ecx, byte [rsp + 705]
    and eax, ecx
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 352]
    lea rsi, [rsp + 448]
    lea rdx, [rsp + 352]
    call ax_m256_select
    mov ecx, eax
    ; recompute mask for Y, Z
    movzx eax, byte [rsp + 704]
    movzx ecx, byte [rsp + 705]
    and eax, ecx
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 384]
    lea rsi, [rsp + 480]
    lea rdx, [rsp + 384]
    call ax_m256_select
    movzx eax, byte [rsp + 704]
    movzx ecx, byte [rsp + 705]
    and eax, ecx
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 416]
    lea rsi, [rsp + 512]
    lea rdx, [rsp + 416]
    call ax_m256_select
    ; select infinity when H == 0 && S1 != S2
    movzx eax, byte [rsp + 704]
    movzx ecx, byte [rsp + 705]
    not ecx
    and eax, ecx
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 352]
    lea rsi, [rsp + 544]
    lea rdx, [rsp + 352]
    call ax_m256_select
    movzx eax, byte [rsp + 704]
    movzx ecx, byte [rsp + 705]
    not ecx
    and eax, ecx
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 384]
    lea rsi, [rsp + 576]
    lea rdx, [rsp + 384]
    call ax_m256_select
    movzx eax, byte [rsp + 704]
    movzx ecx, byte [rsp + 705]
    not ecx
    and eax, ecx
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 416]
    lea rsi, [rsp + 608]
    lea rdx, [rsp + 416]
    call ax_m256_select
    ; if P is infinity choose Q
    movzx eax, byte [rsp + 706]
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 352]
    mov rsi, rbp
    lea rdx, [rsp + 352]
    call ax_m256_select
    movzx eax, byte [rsp + 706]
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 384]
    lea rsi, [rbp + 32]
    lea rdx, [rsp + 384]
    call ax_m256_select
    movzx eax, byte [rsp + 706]
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 416]
    lea rsi, [rbp + 64]
    lea rdx, [rsp + 416]
    call ax_m256_select
    ; if Q is infinity choose P
    movzx eax, byte [rsp + 707]
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 352]
    mov rsi, rbx
    lea rdx, [rsp + 352]
    call ax_m256_select
    movzx eax, byte [rsp + 707]
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 384]
    lea rsi, [rbx + 32]
    lea rdx, [rsp + 384]
    call ax_m256_select
    movzx eax, byte [rsp + 707]
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 416]
    lea rsi, [rbx + 64]
    lea rdx, [rsp + 416]
    call ax_m256_select
    mov rdi, r12
    lea rsi, [rsp + 352]
    call ax_copy32
    lea rdi, [r12 + 32]
    lea rsi, [rsp + 384]
    call ax_copy32
    lea rdi, [r12 + 64]
    lea rsi, [rsp + 416]
    call ax_copy32
    add rsp, 768
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_p256_scalarmult - RDI = out Jacobian, RSI = P Jacobian,
; RDX = 32-byte big-endian scalar.  Constant-time double-and-add.
ax_p256_scalarmult:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 352
    mov r12, rdi
    mov r13, rdx
    ; Pcopy at rsp+192
    lea rdi, [rsp + 192]
    mov rsi, rsi
    mov ecx, 12
    rep movsq
    ; Q = infinity at rsp+0
    lea rdi, [rsp + 0]
    lea rsi, [ax_p256_ctx_p + M256_ONE]
    call ax_copy32
    lea rdi, [rsp + 32]
    lea rsi, [ax_p256_ctx_p + M256_ONE]
    call ax_copy32
    xor eax, eax
    mov [rsp + 64], rax
    mov [rsp + 72], rax
    mov [rsp + 80], rax
    mov [rsp + 88], rax
    mov r14d, 255
.loop:
    mov rdi, rsp
    mov rsi, rsp
    call ax_p256_point_dbl
    lea rdi, [rsp + 96]
    mov rsi, rsp
    lea rdx, [rsp + 192]
    call ax_p256_point_add
    mov eax, r14d
    mov ecx, eax
    and ecx, 7
    shr eax, 3
    mov r8d, 31
    sub r8d, eax
    movzx eax, byte [r13 + r8]
    shr eax, cl
    and eax, 1
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 0]
    call ax_m256_select
    mov ecx, eax
    ; recompute the mask for the other two coordinates
    mov eax, r14d
    mov ecx, eax
    and ecx, 7
    shr eax, 3
    mov r8d, 31
    sub r8d, eax
    movzx eax, byte [r13 + r8]
    shr eax, cl
    and eax, 1
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 32]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 32]
    call ax_m256_select
    mov eax, r14d
    mov ecx, eax
    and ecx, 7
    shr eax, 3
    mov r8d, 31
    sub r8d, eax
    movzx eax, byte [r13 + r8]
    shr eax, cl
    and eax, 1
    neg eax
    mov ecx, eax
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 160]
    lea rdx, [rsp + 64]
    call ax_m256_select
    dec r14d
    jns .loop
    mov rdi, r12
    mov rsi, rsp
    mov ecx, 12
    rep movsq
    add rsp, 352
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; ax_p256_to_affine - RDI = out64 (X||Y big-endian), RSI = Jacobian point.
; EAX = 0, or 1 if the point is at infinity.
ax_p256_to_affine:
    push rbx
    push r12
    sub rsp, 160
    mov rbx, rsi
    mov r12, rdi
    lea rdi, [rbx + 64]
    call ax_p256_is_zero
    test eax, eax
    jnz .inf
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 64]
    lea rdx, [rsp + 0]
    call ax_m256_inv
    ; z2 = zinv^2
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 0]
    mov rdx, rsi
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    ; x = X*z2
    lea rdi, [ax_p256_ctx_p]
    mov rsi, rbx
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 64]
    call ax_m256_mont_mul
    ; y = Y*z2*zinv
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rbx + 32]
    lea rdx, [rsp + 32]
    lea rcx, [rsp + 96]
    call ax_m256_mont_mul
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 0]
    lea rcx, [rsp + 96]
    call ax_m256_mont_mul
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 64]
    lea rdx, [rsp + 64]
    call ax_m256_from_mont
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 96]
    call ax_m256_from_mont
    mov rdi, r12
    lea rsi, [rsp + 64]
    call ax_limbs_to_be32
    lea rdi, [r12 + 32]
    lea rsi, [rsp + 96]
    call ax_limbs_to_be32
    xor eax, eax
    jmp .ret
.inf:
    mov eax, 1
.ret:
    add rsp, 160
    pop r12
    pop rbx
    ret

; ax_p256_on_curve - RDI = X (Montgomery), RSI = Y (Montgomery).
; EAX = 1 if y^2 == x^3 - 3x + b.
ax_p256_on_curve:
    push rbx
    push r12
    sub rsp, 192
    mov rbx, rdi
    mov r12, rsi
    ; y2
    lea rdi, [ax_p256_ctx_p]
    mov rsi, r12
    mov rdx, r12
    lea rcx, [rsp + 0]
    call ax_m256_mont_mul
    ; x2, x3
    lea rdi, [ax_p256_ctx_p]
    mov rsi, rbx
    mov rdx, rbx
    lea rcx, [rsp + 32]
    call ax_m256_mont_mul
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 32]
    mov rdx, rbx
    lea rcx, [rsp + 64]
    call ax_m256_mont_mul
    ; t = 3x
    lea rdi, [ax_p256_ctx_p]
    mov rsi, rbx
    mov rdx, rbx
    lea rcx, [rsp + 96]
    call ax_m256_add
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 96]
    mov rdx, rbx
    lea rcx, [rsp + 96]
    call ax_m256_add
    ; t = x3 - 3x + b
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 64]
    lea rdx, [rsp + 96]
    lea rcx, [rsp + 96]
    call ax_m256_sub
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 96]
    lea rdx, [ax_p256_b_mont]
    lea rcx, [rsp + 96]
    call ax_m256_add
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 96]
    call ax_m256_eq
    add rsp, 192
    pop r12
    pop rbx
    ret

; ax_p256_mod_n_once - RDI = 4 limbs; reduce once modulo n (input < 2^256).
ax_p256_mod_n_once:
    push rbx
    sub rsp, 64
    mov rbx, rdi
    mov rax, [rbx]
    sub rax, [ax_p256_n]
    mov [rsp], rax
    mov rax, [rbx + 8]
    sbb rax, [ax_p256_n + 8]
    mov [rsp + 8], rax
    mov rax, [rbx + 16]
    sbb rax, [ax_p256_n + 16]
    mov [rsp + 16], rax
    mov rax, [rbx + 24]
    sbb rax, [ax_p256_n + 24]
    mov [rsp + 24], rax
    mov rdi, rbx
    lea rsi, [ax_p256_n]
    call ax_ed_lt
    test eax, eax
    jnz .done
    mov rdi, rbx
    mov rsi, rsp
    mov rdx, rbx
    mov ecx, -1
    call ax_m256_select
.done:
    add rsp, 64
    pop rbx
    ret

; p256_ecdh - ECDH on NIST P-256.
; in:  RDI = out64 (X||Y big-endian), RSI = priv32 big-endian,
;      RDX = peer64 (X||Y big-endian)
; out: EAX = 0, or 1 on invalid arguments/keys
p256_ecdh:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 384
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    ; priv
    lea rdi, [rsp + 0]
    mov rsi, rbp
    call ax_be32_to_limbs
    lea rdi, [rsp + 0]
    lea rsi, [ax_p256_n]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [rsp + 0]
    call ax_p256_is_zero
    test eax, eax
    jnz .bad
    ; peer X, Y
    lea rdi, [rsp + 32]
    mov rsi, r12
    call ax_be32_to_limbs
    lea rdi, [rsp + 64]
    lea rsi, [r12 + 32]
    call ax_be32_to_limbs
    lea rdi, [rsp + 32]
    lea rsi, [ax_p256_p]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [rsp + 64]
    lea rsi, [ax_p256_p]
    call ax_ed_lt
    test eax, eax
    jz .bad
    ; to Montgomery and on-curve check
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 32]
    call ax_m256_to_mont
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 64]
    lea rdx, [rsp + 64]
    call ax_m256_to_mont
    lea rdi, [rsp + 32]
    lea rsi, [rsp + 64]
    call ax_p256_on_curve
    test eax, eax
    jz .bad
    ; peer Jacobian at rsp+128: X,Y and Z=1
    lea rdi, [rsp + 96]
    lea rsi, [rsp + 32]
    call ax_copy32
    lea rdi, [rsp + 128]
    lea rsi, [rsp + 64]
    call ax_copy32
    lea rdi, [rsp + 160]
    lea rsi, [ax_p256_ctx_p + M256_ONE]
    call ax_copy32
    lea rdi, [rsp + 320]
    lea rsi, [rsp + 0]
    call ax_limbs_to_be32
    lea rdi, [rsp + 192]
    lea rsi, [rsp + 96]
    lea rdx, [rsp + 320]
    call ax_p256_scalarmult
    mov rdi, rbx
    lea rsi, [rsp + 192]
    call ax_p256_to_affine
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 384
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.err:
    mov eax, 1
    ret

; p256_keypair - derive the P-256 public key Q = d*G (SEC 1 v2 3.2.1).
; in:  RDI = priv32 (d, big-endian), RSI = pub64 (out: X||Y big-endian)
; out: EAX = 0, or 1 on a NULL pointer or d outside [1, n-1].  Callers that
;      draw d from 32 random bytes redraw on 1 (rejection sampling, FIPS 186-5
;      A.2.2; probability about 2^-32 per draw).  The multiplication is the
;      constant-time ax_p256_scalarmult; only the public range test branches.
p256_keypair:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    push rbx
    push rbp
    sub rsp, 136
    mov rbx, rdi
    mov rbp, rsi
    lea rdi, [rsp + 0]
    mov rsi, rbx
    call ax_be32_to_limbs
    lea rdi, [rsp + 0]
    lea rsi, [ax_p256_n]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [rsp + 0]
    call ax_p256_is_zero
    test eax, eax
    jnz .bad
    ; Q = d*G in Jacobian form at rsp+32
    lea rdi, [rsp + 32]
    lea rsi, [ax_p256_g]
    mov rdx, rbx
    call ax_p256_scalarmult
    mov rdi, rbp
    lea rsi, [rsp + 32]
    call ax_p256_to_affine
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 136
    pop rbp
    pop rbx
    ret
.err:
    mov eax, 1
    ret

; p256_ecdsa_verify - ECDSA P-256 verification over a caller-supplied hash.
; in:  RDI = pub64 (X||Y big-endian), RSI = hash32 (big-endian),
;      RDX = sig64 (r||s, big-endian)
; out: EAX = 0 valid, 1 invalid
p256_ecdsa_verify:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 768
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    ; public key X,Y
    lea rdi, [rsp + 0]
    mov rsi, rbx
    call ax_be32_to_limbs
    lea rdi, [rsp + 32]
    lea rsi, [rbx + 32]
    call ax_be32_to_limbs
    lea rdi, [rsp + 0]
    lea rsi, [ax_p256_p]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [rsp + 32]
    lea rsi, [ax_p256_p]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 0]
    lea rdx, [rsp + 0]
    call ax_m256_to_mont
    lea rdi, [ax_p256_ctx_p]
    lea rsi, [rsp + 32]
    lea rdx, [rsp + 32]
    call ax_m256_to_mont
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 32]
    call ax_p256_on_curve
    test eax, eax
    jz .bad
    ; r, s
    lea rdi, [rsp + 128]
    mov rsi, r12
    call ax_be32_to_limbs
    lea rdi, [rsp + 160]
    lea rsi, [r12 + 32]
    call ax_be32_to_limbs
    lea rdi, [rsp + 128]
    lea rsi, [ax_p256_n]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [rsp + 160]
    lea rsi, [ax_p256_n]
    call ax_ed_lt
    test eax, eax
    jz .bad
    lea rdi, [rsp + 128]
    call ax_p256_is_zero
    test eax, eax
    jnz .bad
    lea rdi, [rsp + 160]
    call ax_p256_is_zero
    test eax, eax
    jnz .bad
    ; e = hash mod n
    lea rdi, [rsp + 192]
    mov rsi, rbp
    call ax_be32_to_limbs
    lea rdi, [rsp + 192]
    call ax_p256_mod_n_once
    ; w = s^-1 mod n
    lea rdi, [ax_p256_ctx_n]
    lea rsi, [rsp + 160]
    lea rdx, [rsp + 224]
    call ax_m256_to_mont
    lea rdi, [ax_p256_ctx_n]
    lea rsi, [rsp + 224]
    lea rdx, [rsp + 224]
    call ax_m256_inv
    lea rdi, [ax_p256_ctx_n]
    lea rsi, [rsp + 224]
    lea rdx, [rsp + 256]
    call ax_m256_from_mont
    ; u1 = e*w, u2 = r*w
    lea rdi, [ax_p256_ctx_n]
    lea rsi, [rsp + 192]
    lea rdx, [rsp + 256]
    lea rcx, [rsp + 288]
    call ax_m256_mulmod
    lea rdi, [ax_p256_ctx_n]
    lea rsi, [rsp + 128]
    lea rdx, [rsp + 256]
    lea rcx, [rsp + 320]
    call ax_m256_mulmod
    ; public key Jacobian at 352: X,Y,Z=1
    lea rdi, [rsp + 352]
    lea rsi, [rsp + 0]
    call ax_copy32
    lea rdi, [rsp + 384]
    lea rsi, [rsp + 32]
    call ax_copy32
    lea rdi, [rsp + 416]
    lea rsi, [ax_p256_ctx_p + M256_ONE]
    call ax_copy32
    ; P1 = u1*G
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 288]
    call ax_limbs_to_be32
    lea rdi, [rsp + 448]
    lea rsi, [ax_p256_g]
    lea rdx, [rsp + 64]
    call ax_p256_scalarmult
    ; P2 = u2*Q
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 320]
    call ax_limbs_to_be32
    lea rdi, [rsp + 544]
    lea rsi, [rsp + 352]
    lea rdx, [rsp + 64]
    call ax_p256_scalarmult
    ; R = P1 + P2 at 448
    lea rdi, [rsp + 448]
    lea rsi, [rsp + 448]
    lea rdx, [rsp + 544]
    call ax_p256_point_add
    lea rdi, [rsp + 640]
    lea rsi, [rsp + 448]
    call ax_p256_to_affine
    test eax, eax
    jnz .bad
    ; x mod n == r ?
    lea rdi, [rsp + 640]
    lea rsi, [rsp + 640]
    call ax_be32_to_limbs
    lea rdi, [rsp + 640]
    call ax_p256_mod_n_once
    lea rdi, [rsp + 640]
    lea rsi, [rsp + 128]
    call ax_m256_eq
    test eax, eax
    jz .bad
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 768
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.err:
    mov eax, 1
    ret

; ------------------------------------------------------ P-256 constants ---
section '.rodata' align 16

ax_p256_ctx_p:
    dq 0xffffffffffffffff, 0x00000000ffffffff, 0x0000000000000000, 0xffffffff00000001
    dq 0x0000000000000003, 0xfffffffbffffffff, 0xfffffffffffffffe, 0x00000004fffffffd
    dq 0x0000000000000001
    dq 0xfffffffffffffffd, 0x00000000ffffffff, 0x0000000000000000, 0xffffffff00000001
    dq 0x0000000000000001, 0xffffffff00000000, 0xffffffffffffffff, 0x00000000fffffffe

ax_p256_ctx_n:
    dq 0xf3b9cac2fc632551, 0xbce6faada7179e84, 0xffffffffffffffff, 0xffffffff00000000
    dq 0x83244c95be79eea2, 0x4699799c49bd6fa6, 0x2845b2392b6bec59, 0x66e12d94f3d95620
    dq 0xccd1c8aaee00bc4f
    dq 0xf3b9cac2fc63254f, 0xbce6faada7179e84, 0xffffffffffffffff, 0xffffffff00000000
    dq 0x0c46353d039cdaaf, 0x4319055258e8617b, 0x0000000000000000, 0x00000000ffffffff

ax_p256_b_mont:
    dq 0xd89cdf6229c4bddf, 0xacf005cd78843090, 0xe5a220abf7212ed6, 0xdc30061d04874834

ax_p256_p:
    dq 0xffffffffffffffff, 0x00000000ffffffff, 0x0000000000000000, 0xffffffff00000001
ax_p256_n:
    dq 0xf3b9cac2fc632551, 0xbce6faada7179e84, 0xffffffffffffffff, 0xffffffff00000000

ax_p256_g:
    dq 0x79e730d418a9143c, 0x75ba95fc5fedb601, 0x79fb732b77622510, 0x18905f76a53755c6
    dq 0xddf25357ce95560a, 0x8b4ab8e4ba19e45c, 0xd2e88688dd21f325, 0x8571ff1825885d85
    dq 0x0000000000000001, 0xffffffff00000000, 0xffffffffffffffff, 0x00000000fffffffe

; ------------------------------------------------------------------ RSA ---
; Big-endian byte strings; limbs are little-endian u64.  Montgomery context:
;   [0] = modulus limb pointer, [8] = limb count, [16] = -n^-1 mod 2^64.

section '.text' executable

; ax_rsa_mont_mul - RDI = ctx, RSI = a, RDX = b, RCX = out.
ax_rsa_mont_mul:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 544
    mov rbx, rdi
    mov r12, [rbx]              ; modulus
    mov rbp, [rbx + 8]          ; k
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    ; zero t[0..k+1]
    xor eax, eax
    xor ecx, ecx
.zero:
    mov [rsp + rcx*8], rax
    inc rcx
    lea rdx, [rbp + 2]
    cmp rcx, rdx
    jb .zero
    xor r9d, r9d
.outer:
    mov r11, [r14 + r9*8]
    xor r8d, r8d
    xor ecx, ecx
.inner:
    mov rax, [r13 + rcx*8]
    mul r11
    add rax, [rsp + rcx*8]
    adc rdx, 0
    add rax, r8
    adc rdx, 0
    mov [rsp + rcx*8], rax
    mov r8, rdx
    inc rcx
    cmp rcx, rbp
    jb .inner
    mov rax, [rsp + rbp*8]
    add rax, r8
    mov [rsp + rbp*8], rax
    setc r8b
    movzx r8d, r8b
    mov [rsp + rbp*8 + 8], r8
    mov rax, [rsp]
    mul qword [rbx + 16]
    mov r10, rax
    mov rax, r10
    mul qword [r12]
    add rax, [rsp]
    adc rdx, 0
    mov r8, rdx
    mov ecx, 1
.red:
    mov rax, r10
    mul qword [r12 + rcx*8]
    add rax, [rsp + rcx*8]
    adc rdx, 0
    add rax, r8
    adc rdx, 0
    mov [rsp + rcx*8 - 8], rax
    mov r8, rdx
    inc rcx
    cmp rcx, rbp
    jb .red
    mov rax, [rsp + rbp*8]
    add rax, r8
    mov [rsp + rbp*8 - 8], rax
    setc r8b
    movzx r8d, r8b
    mov rax, [rsp + rbp*8 + 8]
    add rax, r8
    mov [rsp + rbp*8], rax
    inc r9
    cmp r9, rbp
    jb .outer
    ; conditional subtraction
    mov rax, [rsp + rbp*8]
    test rax, rax
    jnz .sub
    mov rcx, rbp
.cmp:
    dec rcx
    mov rax, [rsp + rcx*8]
    cmp rax, [r12 + rcx*8]
    jb .copy
    ja .sub
    test rcx, rcx
    jnz .cmp
.sub:
    xor edx, edx
    mov rcx, rbp
    clc
.subloop:
    mov rax, [r12 + rdx*8]
    sbb [rsp + rdx*8], rax
    inc rdx
    dec rcx
    jnz .subloop
.copy:
    xor ecx, ecx
.cp:
    mov rax, [rsp + rcx*8]
    mov [r15 + rcx*8], rax
    inc rcx
    cmp rcx, rbp
    jb .cp
    add rsp, 544
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_rsa_dbl_mod - RDI = ctx, RSI = value (in/out).  value = 2*value mod n.
ax_rsa_dbl_mod:
    push rbx
    mov rbx, rdi
    mov rcx, [rbx + 8]
    xor edx, edx
    clc
.add:
    mov rax, [rsi + rdx*8]
    adc rax, rax
    mov [rsi + rdx*8], rax
    inc rdx
    dec rcx
    jnz .add
    setc r8b
    movzx r8d, r8b
    test r8d, r8d
    jnz .sub
    ; compare with modulus
    mov rcx, [rbx + 8]
    mov r9, [rbx]
.cmp:
    dec rcx
    mov rax, [rsi + rcx*8]
    cmp rax, [r9 + rcx*8]
    jb .done
    ja .sub
    test rcx, rcx
    jnz .cmp
.sub:
    mov r9, [rbx]
    mov rcx, [rbx + 8]
    xor edx, edx
    clc
.subloop:
    mov rax, [r9 + rdx*8]
    sbb [rsi + rdx*8], rax
    inc rdx
    dec rcx
    jnz .subloop
.done:
    pop rbx
    ret

; ax_rsa_lt - RDI = a, RSI = b, RDX = k.  EAX = 1 if a < b.
ax_rsa_lt:
    mov rcx, rdx
.loop:
    dec rcx
    mov rax, [rdi + rcx*8]
    cmp rax, [rsi + rcx*8]
    jb .lt
    ja .ge
    test rcx, rcx
    jnz .loop
.ge:
    xor eax, eax
    ret
.lt:
    mov eax, 1
    ret

; ax_rsa_load_be - RDI = out limbs, RSI = big-endian bytes, RDX = len,
; RCX = limb count.  Zero-pads on the left.
ax_rsa_load_be:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov rbx, rcx
    xor eax, eax
    xor ecx, ecx
.zero:
    mov [r12 + rcx*8], rax
    inc rcx
    cmp rcx, rbx
    jb .zero
    xor r8d, r8d
.bytes:
    cmp r8, rdx
    jae .done
    mov r9, rdx
    dec r9
    sub r9, r8
    movzx eax, byte [r13 + r9]
    mov r10, r8
    shr r10, 3
    mov r11, r8
    and r11, 7
    shl r11, 3
    mov ecx, r11d
    shl rax, cl
    or [r12 + r10*8], rax
    inc r8
    jmp .bytes
.done:
    pop r13
    pop r12
    pop rbx
    ret

; ax_rsa_store_be - RDI = out bytes, RSI = limbs, RDX = len, RCX = limb count.
ax_rsa_store_be:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov rbx, rcx
    xor r8d, r8d
.bytes:
    cmp r8, rdx
    jae .done
    mov r9, r8
    shr r9, 3
    mov rax, [r13 + r9*8]
    mov r10, r8
    and r10, 7
    shl r10, 3
    mov ecx, r10d
    shr rax, cl
    mov r9, rdx
    dec r9
    sub r9, r8
    mov [r12 + r9], al
    inc r8
    jmp .bytes
.done:
    pop r13
    pop r12
    pop rbx
    ret

; ax_rsa_pub_op - RSA public operation: EM = sig^e mod n.
; in:  RDI = EM out (nlen bytes), RSI = n, RDX = nlen, RCX = e, R8 = elen,
;      R9 = sig, [rsp+8] = siglen
; out: EAX = 0, or 1 on invalid input / sig >= n
ax_rsa_pub_op:
    mov r10, [rsp + 8]          ; siglen
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 2816
    mov [rsp + 0], r10
    mov [rsp + 8], rsi
    mov [rsp + 16], rdx
    mov [rsp + 24], rcx
    mov [rsp + 32], r8
    mov [rsp + 40], r9
    mov [rsp + 48], rdi
    ; validate lengths
    test rsi, rsi
    jz .bad
    test r9, r9
    jz .bad
    cmp rdx, 64
    jb .bad
    cmp rdx, 512
    ja .bad
    test rdx, rdx
    jz .bad
    mov rax, rdx
    add rax, 7
    shr rax, 3
    mov [rsp + 56], rax         ; k
    test r8, r8
    jz .bad
    cmp r8, 8
    ja .bad
    cmp r10, rdx                ; siglen must equal nlen
    jne .bad
    ; n odd?
    test byte [rsi + rdx - 1], 1
    jz .bad
    ; load modulus
    lea rdi, [rsp + 128]
    mov rsi, [rsp + 8]
    mov rdx, [rsp + 16]
    mov rcx, [rsp + 56]
    call ax_rsa_load_be
    ; n0inv = -n^-1 mod 2^64
    mov rax, [rsp + 128]
    mov rcx, rax
    mov edx, 6
.ninv:
    mov r8, rcx
    imul r8, rax
    neg r8
    add r8, 2
    imul rcx, r8
    dec edx
    jnz .ninv
    neg rcx
    mov [rsp + 80], rcx
    lea rax, [rsp + 128]
    mov [rsp + 64], rax
    mov rax, [rsp + 56]
    mov [rsp + 72], rax
    ; load signature into base
    lea rdi, [rsp + 640]
    mov rsi, [rsp + 40]
    mov rdx, [rsp + 0]
    mov rcx, [rsp + 56]
    call ax_rsa_load_be
    ; base < n?
    lea rdi, [rsp + 640]
    lea rsi, [rsp + 128]
    mov rdx, [rsp + 56]
    call ax_rsa_lt
    test eax, eax
    jz .bad
    ; one = 1
    lea rdi, [rsp + 2176]
    lea rsi, [rsp + 2176]
    mov rcx, [rsp + 56]
    xor eax, eax
.zone:
    mov [rdi], rax
    add rdi, 8
    dec rcx
    jnz .zone
    mov qword [rsp + 2176], 1
    ; result = R mod n: copy one then double 64*k times
    lea rdi, [rsp + 1664]
    lea rsi, [rsp + 2176]
    mov rcx, [rsp + 56]
.zres:
    mov rax, [rsi]
    mov [rdi], rax
    add rsi, 8
    add rdi, 8
    dec rcx
    jnz .zres
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 1664]
    mov rcx, [rsp + 56]
    shl rcx, 6
.dres:
    push rcx
    call ax_rsa_dbl_mod
    pop rcx
    dec rcx
    jnz .dres
    ; baseM = base * R mod n
    lea rdi, [rsp + 1152]
    lea rsi, [rsp + 640]
    mov rcx, [rsp + 56]
.zb:
    mov rax, [rsi]
    mov [rdi], rax
    add rsi, 8
    add rdi, 8
    dec rcx
    jnz .zb
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 1152]
    mov rcx, [rsp + 56]
    shl rcx, 6
.db:
    push rcx
    call ax_rsa_dbl_mod
    pop rcx
    dec rcx
    jnz .db
    ; exponentiation
    mov rax, [rsp + 32]         ; elen
    shl rax, 3
    dec rax
    mov r15, rax                ; bit index
.exp:
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 1664]
    lea rdx, [rsp + 1664]
    lea rcx, [rsp + 1664]
    call ax_rsa_mont_mul
    mov rax, r15
    mov rcx, rax
    and ecx, 7
    shr rax, 3
    mov rdx, [rsp + 32]
    dec rdx
    sub rdx, rax
    mov rsi, [rsp + 24]
    movzx eax, byte [rsi + rdx]
    shr eax, cl
    and eax, 1
    jz .nobit
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 1664]
    lea rdx, [rsp + 1152]
    lea rcx, [rsp + 1664]
    call ax_rsa_mont_mul
.nobit:
    dec r15
    jns .exp
    ; from Montgomery
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 1664]
    lea rdx, [rsp + 2176]
    lea rcx, [rsp + 1664]
    call ax_rsa_mont_mul
    ; store EM
    mov rdi, [rsp + 48]
    lea rsi, [rsp + 1664]
    mov rdx, [rsp + 16]
    mov rcx, [rsp + 56]
    call ax_rsa_store_be
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 2816
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_mgf1_sha256 - RDI = out, RSI = outlen, RDX = seed, RCX = seedlen.
ax_mgf1_sha256:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 200
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    xor ebx, ebx
.block:
    test r13, r13
    jz .done
    mov rdi, rsp
    call ax_sha256_init
    mov rdi, rsp
    mov rsi, r14
    mov rdx, r15
    call ax_sha256_update
    mov eax, ebx
    bswap eax
    mov [rsp + 160], eax
    mov rdi, rsp
    lea rsi, [rsp + 160]
    mov edx, 4
    call ax_sha256_update
    mov rdi, rsp
    lea rsi, [rsp + 128]
    call ax_sha256_final
    mov rbp, 32
    cmp r13, rbp
    jae .full
    mov rbp, r13
.full:
    xor ecx, ecx
.copy:
    cmp rcx, rbp
    jae .copied
    mov al, [rsp + 128 + rcx]
    mov [r12 + rcx], al
    inc rcx
    jmp .copy
.copied:
    add r12, rbp
    sub r13, rbp
    inc ebx
    jmp .block
.done:
    add rsp, 200
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; ---------------------------------------------------- RSA PKCS#1 v1.5 ---
; SHA-256 DigestInfo prefix (19 bytes).
; in:  RDI = n, RSI = nlen, RDX = e, RCX = elen, R8 = msg, R9 = msglen,
;      [rsp+8] = sig, [rsp+16] = siglen
; out: EAX = 0 valid, 1 invalid.
rsa_pkcs1_v15_verify:
    mov r10, [rsp + 8]
    mov r11, [rsp + 16]
    test rdi, rdi
    jz .bad0
    test rdx, rdx
    jz .bad0
    test r8, r8
    jz .bad0
    test r10, r10
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 768
    mov [rsp + 640], rdi
    mov [rsp + 648], rsi
    mov [rsp + 656], rdx
    mov [rsp + 664], rcx
    mov [rsp + 672], r8
    mov [rsp + 680], r9
    mov [rsp + 688], r10
    mov [rsp + 696], r11
    ; hash message
    mov rdi, [rsp + 672]
    mov rsi, [rsp + 680]
    lea rdx, [rsp + 512]
    call ax_sha256
    ; EM = sig^e mod n
    lea rdi, [rsp + 0]
    mov rsi, [rsp + 640]
    mov rdx, [rsp + 648]
    mov rcx, [rsp + 656]
    mov r8, [rsp + 664]
    mov r9, [rsp + 688]
    mov rax, [rsp + 696]
    push rax
    call ax_rsa_pub_op
    add rsp, 8
    test eax, eax
    jnz .bad
    ; length check
    mov rbx, [rsp + 648]
    cmp rbx, 62
    jb .bad
    ; 00 01
    cmp byte [rsp + 0], 0
    jne .bad
    cmp byte [rsp + 1], 1
    jne .bad
    ; PS length
    mov rcx, rbx
    sub rcx, 3
    sub rcx, 51
    xor edx, edx
.ps:
    cmp rdx, rcx
    jae .psend
    cmp byte [rsp + 2 + rdx], 0xff
    jne .bad
    inc rdx
    jmp .ps
.psend:
    lea rdi, [rsp + 2 + rcx]
    cmp byte [rdi], 0
    jne .bad
    inc rdi
    ; DigestInfo
    xor edx, edx
.di:
    cmp edx, 19
    jae .diend
    mov al, [ax_rsa_sha256_digestinfo + rdx]
    cmp [rdi + rdx], al
    jne .bad
    inc edx
    jmp .di
.diend:
    add rdi, 19
    xor edx, edx
.hash:
    cmp edx, 32
    jae .ok
    mov al, [rsp + 512 + rdx]
    cmp [rdi + rdx], al
    jne .bad
    inc edx
    jmp .hash
.ok:
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 768
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret

; -------------------------------------------------------- RSA PSS-SHA256 ---
; in: same argument layout as rsa_pkcs1_v15_verify; MGF1-SHA256, salt = 32.
rsa_pss_sha256_verify:
    mov r10, [rsp + 8]
    mov r11, [rsp + 16]
    test rdi, rdi
    jz .bad0
    test rdx, rdx
    jz .bad0
    test r8, r8
    jz .bad0
    test r10, r10
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 1664
    mov [rsp + 1536], rdi
    mov [rsp + 1544], rsi
    mov [rsp + 1552], rdx
    mov [rsp + 1560], rcx
    mov [rsp + 1568], r8
    mov [rsp + 1576], r9
    mov [rsp + 1584], r10
    mov [rsp + 1592], r11
    ; mHash
    mov rdi, [rsp + 1568]
    mov rsi, [rsp + 1576]
    lea rdx, [rsp + 1408]
    call ax_sha256
    ; EM
    lea rdi, [rsp + 0]
    mov rsi, [rsp + 1536]
    mov rdx, [rsp + 1544]
    mov rcx, [rsp + 1552]
    mov r8, [rsp + 1560]
    mov r9, [rsp + 1584]
    mov rax, [rsp + 1592]
    push rax
    call ax_rsa_pub_op
    add rsp, 8
    test eax, eax
    jnz .bad
    ; modBits and emLen
    mov rbx, [rsp + 1544]
    cmp rbx, 66
    jb .bad
    mov rsi, [rsp + 1536]
    movzx eax, byte [rsi]
    bsr eax, eax
    lea rbp, [rbx - 1]
    shl rbp, 3
    add rbp, rax
    inc rbp                     ; modBits
    dec rbp                     ; emBits
    mov r12, rbp
    add r12, 7
    shr r12, 3                  ; emLen
    cmp r12, rbx
    ja .bad
    jz .aligned
    mov rcx, rbx
    sub rcx, r12
    xor edx, edx
.lead:
    cmp rdx, rcx
    jae .nolead
    cmp byte [rsp + rdx], 0
    jne .bad
    inc rdx
    jmp .lead
.nolead:
    test rcx, rcx
    jz .aligned
    ; move the low emLen bytes to the start of the buffer
    mov rdi, rsp
    lea rsi, [rsp + rcx]
    mov rdx, r12
    push rcx
    mov rcx, rdx
    rep movsb
    pop rcx
.aligned:
    cmp r12, 66
    jb .bad
    ; H is the 32 bytes before the trailer
    lea r15, [rsp + r12 - 33]
    lea rdi, [rsp + r12 - 1]
    cmp byte [rdi], 0xbc
    jne .bad
    ; unused = 8*emLen - emBits
    mov rax, r12
    shl rax, 3
    sub rax, rbp
    mov r13, rax
    test r13, r13
    jz .nountop
    mov ecx, 8
    sub ecx, r13d
    movzx eax, byte [rsp]
    shr eax, cl
    test eax, eax
    jnz .bad
.nountop:
    ; dbMask = MGF1(H, emLen - 33)
    lea rdi, [rsp + 512]
    mov rsi, r12
    sub rsi, 33
    mov rdx, r15
    mov ecx, 32
    call ax_mgf1_sha256
    ; DB = maskedDB XOR dbMask
    mov rcx, r12
    sub rcx, 33
    xor edx, edx
.xor:
    cmp rdx, rcx
    jae .xored
    mov al, [rsp + rdx]
    xor al, [rsp + 512 + rdx]
    mov [rsp + 512 + rdx], al
    inc rdx
    jmp .xor
.xored:
    ; clear unused high bits
    mov ecx, r13d
    mov edx, 0xff
    shr edx, cl
    mov al, [rsp + 512]
    and al, dl
    mov [rsp + 512], al
    ; PS (zeros) || 0x01 || salt
    mov rbx, r12
    sub rbx, 66
    xor edx, edx
.ps:
    cmp rdx, rbx
    jae .psend
    cmp byte [rsp + 512 + rdx], 0
    jne .bad
    inc rdx
    jmp .ps
.psend:
    lea rsi, [rsp + 512 + rbx]
    cmp byte [rsi], 1
    jne .bad
    inc rsi
    mov r14, rsi                 ; salt
    ; H' = SHA256(0^8 || mHash || salt)
    mov qword [rsp + 1360], 0
    lea rdi, [rsp + 1440]
    call ax_sha256_init
    lea rdi, [rsp + 1440]
    lea rsi, [rsp + 1360]
    mov edx, 8
    call ax_sha256_update
    lea rdi, [rsp + 1440]
    lea rsi, [rsp + 1408]
    mov edx, 32
    call ax_sha256_update
    lea rdi, [rsp + 1440]
    mov rsi, r14
    mov edx, 32
    call ax_sha256_update
    lea rdi, [rsp + 1440]
    lea rsi, [rsp + 1560]
    call ax_sha256_final
    lea rdi, [rsp + 1560]
    mov rsi, r15
    mov edx, 32
    call ax_memcmp
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 1664
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret

section '.rodata' align 16
ax_rsa_sha256_digestinfo:
    db 0x30,0x31,0x30,0x0d,0x06,0x09,0x60,0x86,0x48,0x01,0x65,0x03,0x04,0x02,0x01,0x05,0x00,0x04,0x20

; ---------------------------------------------------------- ML-KEM-768 ---
; Coefficients modulo q = 3329 are u16 in 512-byte polynomials.  Arithmetic
; is reduced after every operation; products use Barrett reduction with
; mu = 5039 and one conditional subtraction.

section '.text' executable

; ax_ky_barrett - EDI = a, ESI = b (< q).  EAX = a*b mod q.
ax_ky_barrett:
    mov eax, edi
    imul rax, rsi
    mov rcx, rax
    imul rcx, rcx, 5039
    shr rcx, 24
    imul rcx, rcx, 3329
    sub rax, rcx
    mov ecx, eax
    sub ecx, 3329
    cmp eax, 3329
    cmovae eax, ecx
    ret

; ax_ky_compress - EDI = x, ESI = d.  EAX = round(2^d*x/q) mod 2^d.
ax_ky_compress:
    mov r8d, esi
    mov eax, edi
    mov ecx, r8d
    shl eax, cl
    add eax, 1664
    mov edx, eax
    mov rax, rdx
    imul rax, rax, 1290168
    shr rax, 32
    mov ecx, r8d
    mov edx, 1
    shl edx, cl
    dec edx
    and eax, edx
    ret

; ax_ky_decompress - EDI = y, ESI = d.  EAX = round(q*y/2^d).
ax_ky_decompress:
    mov ecx, esi
    mov eax, edi
    imul eax, eax, 3329
    mov edx, 1
    shl edx, cl
    shr edx, 1
    add eax, edx
    shr eax, cl
    ret

; ax_ky_zero - RDI = polynomial.
ax_ky_zero:
    xor eax, eax
    xor ecx, ecx
.loop:
    mov [rdi + rcx*2], ax
    inc ecx
    cmp ecx, 256
    jb .loop
    ret

; ax_ky_copy - RDI = dst, RSI = src.
ax_ky_copy:
    xor ecx, ecx
.loop:
    mov ax, [rsi + rcx*2]
    mov [rdi + rcx*2], ax
    inc ecx
    cmp ecx, 256
    jb .loop
    ret

; ax_ky_add - RDI = out, RSI = a, RDX = b.
ax_ky_add:
    xor ecx, ecx
.loop:
    movzx eax, word [rsi + rcx*2]
    movzx r8d, word [rdx + rcx*2]
    add eax, r8d
    mov r8d, eax
    sub r8d, 3329
    cmp eax, 3329
    cmovae eax, r8d
    mov [rdi + rcx*2], ax
    inc ecx
    cmp ecx, 256
    jb .loop
    ret

; ax_ky_sub - RDI = out, RSI = a, RDX = b.
ax_ky_sub:
    xor ecx, ecx
.loop:
    movzx eax, word [rsi + rcx*2]
    movzx r8d, word [rdx + rcx*2]
    sub eax, r8d
    mov r8d, eax
    add r8d, 3329
    test eax, eax
    cmovs eax, r8d
    mov [rdi + rcx*2], ax
    inc ecx
    cmp ecx, 256
    jb .loop
    ret

; ax_ky_ntt - RDI = polynomial (in place), FIPS 203 Algorithm 9.
ax_ky_ntt:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    lea r12, [ax_ky_zetas]
    mov r13d, 1
    mov r14d, 128
.len:
    xor r15d, r15d
.start:
    movzx r10d, word [r12 + r13*2]
    inc r13d
    mov r8d, r15d
.j:
    lea rcx, [r8 + r14]
    movzx esi, word [rbx + rcx*2]
    mov edi, r10d
    call ax_ky_barrett
    mov r9d, eax
    lea rcx, [r8 + r14]
    movzx edx, word [rbx + r8*2]
    mov esi, edx
    sub esi, r9d
    lea edi, [rsi + 3329]
    cmovs esi, edi
    mov [rbx + rcx*2], si
    add edx, r9d
    mov edi, edx
    sub edi, 3329
    cmp edx, 3329
    cmovae edx, edi
    mov [rbx + r8*2], dx
    inc r8d
    lea rcx, [r15 + r14]
    cmp r8d, ecx
    jb .j
    lea r15d, [r15 + r14*2]
    cmp r15d, 256
    jb .start
    shr r14d, 1
    cmp r14d, 1
    ja .len
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_ky_intt - RDI = polynomial (in place), FIPS 203 Algorithm 10.
ax_ky_intt:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    lea r12, [ax_ky_zetas]
    mov r13d, 127
    mov r14d, 2
.len:
    xor r15d, r15d
.start:
    movzx r10d, word [r12 + r13*2]
    dec r13d
    mov r8d, r15d
.j:
    lea rcx, [r8 + r14]
    movzx edx, word [rbx + r8*2]
    movzx esi, word [rbx + rcx*2]
    mov eax, edx
    add eax, esi
    mov edi, eax
    sub edi, 3329
    cmp eax, 3329
    cmovae eax, edi
    mov [rbx + r8*2], ax
    sub esi, edx
    lea edi, [rsi + 3329]
    cmovs esi, edi
    mov edi, r10d
    call ax_ky_barrett
    lea rcx, [r8 + r14]
    mov [rbx + rcx*2], ax
    inc r8d
    lea rcx, [r15 + r14]
    cmp r8d, ecx
    jb .j
    lea r15d, [r15 + r14*2]
    cmp r15d, 256
    jb .start
    shl r14d, 1
    cmp r14d, 128
    jbe .len
    xor r8d, r8d
.fin:
    movzx esi, word [rbx + r8*2]
    mov edi, 3303
    call ax_ky_barrett
    mov [rbx + r8*2], ax
    inc r8d
    cmp r8d, 256
    jb .fin
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_ky_pmul - RDI = out, RSI = a, RDX = b.  Negacyclic product mod q.
ax_ky_pmul:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    xor eax, eax
    xor ecx, ecx
.z:
    mov [rbx + rcx*2], ax
    inc ecx
    cmp ecx, 256
    jb .z
    xor r13d, r13d
.outer:
    movzx r15d, word [rbp + r13*2]
    xor r14d, r14d
.inner:
    mov edi, r15d
    movzx esi, word [r12 + r14*2]
    call ax_ky_barrett
    lea rcx, [r13 + r14]
    cmp ecx, 256
    jb .pos
    sub ecx, 256
    movzx edx, word [rbx + rcx*2]
    sub edx, eax
    lea esi, [rdx + 3329]
    test edx, edx
    cmovs edx, esi
    mov [rbx + rcx*2], dx
    jmp .next
.pos:
    movzx edx, word [rbx + rcx*2]
    add edx, eax
    mov esi, edx
    sub esi, 3329
    cmp edx, 3329
    cmovae edx, esi
    mov [rbx + rcx*2], dx
.next:
    inc r14d
    cmp r14d, 256
    jb .inner
    inc r13d
    cmp r13d, 256
    jb .outer
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_ky_enc - RDI = out, RSI = polynomial, EDX = d.  Packs 256 d-bit values.
ax_ky_enc:
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov r14d, 1
    mov ecx, r13d
    shl r14d, cl
    dec r14d
    xor r10d, r10d
    xor r9d, r9d
    xor r8d, r8d
    xor r11d, r11d
.loop:
    movzx eax, word [r12 + r11*2]
    and eax, r14d
    mov ecx, r9d
    shl eax, cl
    or r10d, eax
    add r9d, r13d
.flush:
    cmp r9d, 8
    jb .noflush
    mov eax, r10d
    mov [rbx + r8], al
    inc r8d
    shr r10d, 8
    sub r9d, 8
    jmp .flush
.noflush:
    inc r11d
    cmp r11d, 256
    jb .loop
    test r9d, r9d
    jz .done
    mov eax, r10d
    mov [rbx + r8], al
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_ky_dec - RDI = polynomial, RSI = packed input, EDX = d.
ax_ky_dec:
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov r14d, 1
    mov ecx, r13d
    shl r14d, cl
    dec r14d
    xor r10d, r10d
    xor r9d, r9d
    xor r8d, r8d
    xor r11d, r11d
.loop:
    mov ecx, r9d
    cmp ecx, r13d
    jae .have
    movzx eax, byte [r12 + r8]
    inc r8d
    shl eax, cl
    or r10d, eax
    add r9d, 8
    jmp .loop
.have:
    mov eax, r10d
    and eax, r14d
    mov [rbx + r11*2], ax
    mov ecx, r13d
    shr r10d, cl
    sub r9d, r13d
    inc r11d
    cmp r11d, 256
    jb .loop
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ax_ky_enc_compress - RDI = out, RSI = polynomial, EDX = d.
ax_ky_enc_compress:
    push rbx
    push r12
    push r13
    sub rsp, 512
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    xor ecx, ecx
.loop:
    movzx edi, word [r12 + rcx*2]
    mov esi, r13d
    push rcx
    call ax_ky_compress
    pop rcx
    mov [rsp + rcx*2], ax
    inc ecx
    cmp ecx, 256
    jb .loop
    mov rdi, rbx
    mov rsi, rsp
    mov edx, r13d
    call ax_ky_enc
    add rsp, 512
    pop r13
    pop r12
    pop rbx
    ret

; ax_ky_cbd2 - RDI = polynomial, RSI = 128-byte PRF output (eta = 2).
ax_ky_cbd2:
    xor ecx, ecx
.loop:
    movzx eax, byte [rsi + rcx]
    mov edx, eax
    and edx, 0x0f
    mov r8d, edx
    and r8d, 1
    mov r9d, edx
    shr r9d, 1
    and r9d, 1
    add r8d, r9d
    mov r9d, edx
    shr r9d, 2
    and r9d, 1
    mov r10d, edx
    shr r10d, 3
    and r10d, 1
    add r9d, r10d
    sub r8d, r9d
    lea r9d, [r8 + 3329]
    cmovs r8d, r9d
    mov [rdi + rcx*4], r8w
    shr eax, 4
    mov r8d, eax
    and r8d, 1
    mov r9d, eax
    shr r9d, 1
    and r9d, 1
    add r8d, r9d
    mov r9d, eax
    shr r9d, 2
    and r9d, 1
    mov r10d, eax
    shr r10d, 3
    and r10d, 1
    add r9d, r10d
    sub r8d, r9d
    lea r9d, [r8 + 3329]
    cmovs r8d, r9d
    mov [rdi + rcx*4 + 2], r8w
    inc ecx
    cmp ecx, 128
    jb .loop
    ret

; ax_ky_prf - RDI = polynomial, RSI = 32-byte seed, EDX = counter.
ax_ky_prf:
    push rbx
    push r12
    push r13
    sub rsp, 448
    mov rbx, rdi
    xor ecx, ecx
.cp:
    mov al, [rsi + rcx]
    mov [rsp + rcx], al
    inc ecx
    cmp ecx, 32
    jb .cp
    mov [rsp + 32], dl
    lea rdi, [rsp + 64]
    mov esi, 136
    call keccak_init
    lea rdi, [rsp + 64]
    mov rsi, rsp
    mov edx, 33
    call keccak_absorb
    lea rdi, [rsp + 64]
    mov esi, 0x1f
    call keccak_final
    lea rdi, [rsp + 64]
    lea rsi, [rsp + 280]
    mov edx, 128
    call keccak_squeeze
    mov rdi, rbx
    lea rsi, [rsp + 280]
    call ax_ky_cbd2
    add rsp, 448
    pop r13
    pop r12
    pop rbx
    ret

; ax_ky_sample - RDI = polynomial, RSI = rho, EDX = j, ECX = i.
; SampleNTT(rho || j || i).
ax_ky_sample:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 288
    mov rbx, rdi
    xor r8d, r8d
.cp:
    mov al, [rsi + r8]
    mov [rsp + r8], al
    inc r8d
    cmp r8d, 32
    jb .cp
    mov [rsp + 32], dl
    mov [rsp + 33], cl
    lea rdi, [rsp + 40]
    mov esi, 168
    call keccak_init
    lea rdi, [rsp + 40]
    mov rsi, rsp
    mov edx, 34
    call keccak_absorb
    lea rdi, [rsp + 40]
    mov esi, 0x1f
    call keccak_final
    xor r12d, r12d
.gen:
    cmp r12d, 256
    jae .done
    lea rdi, [rsp + 40]
    lea rsi, [rsp + 248]
    mov edx, 3
    call keccak_squeeze
    movzx eax, byte [rsp + 248]
    movzx ecx, byte [rsp + 249]
    movzx edx, byte [rsp + 250]
    mov r13d, ecx
    and r13d, 15
    shl r13d, 8
    add r13d, eax
    shr ecx, 4
    mov r14d, edx
    shl r14d, 4
    add r14d, ecx
    cmp r13d, 3329
    jae .skip1
    mov [rbx + r12*2], r13w
    inc r12d
    cmp r12d, 256
    jae .done
.skip1:
    cmp r14d, 3329
    jae .gen
    mov [rbx + r12*2], r14w
    inc r12d
    jmp .gen
.done:
    add rsp, 288
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Zetas: 17^BitRev7(i) mod 3329.
section '.rodata' align 16
ax_ky_zetas:
    dw 1,1729,2580,3289,2642,630,1897,848,1062,1919,193,797,2786,3260,569,1746
    dw 296,2447,1339,1476,3046,56,2240,1333,1426,2094,535,2882,2393,2879,1974,821
    dw 289,331,3253,1756,1197,2304,2277,2055,650,1977,2513,632,2865,33,1320,1915
    dw 2319,1435,807,452,1438,2868,1534,2402,2647,2617,1481,648,2474,3110,1227,910
    dw 17,2761,583,2649,1637,723,2288,1100,1409,2662,3281,233,756,2156,3015,3050
    dw 1703,1651,2789,1789,1847,952,1461,2687,939,2308,2437,2388,733,2337,268,641
    dw 1584,2298,2037,3220,375,2549,2090,1645,1063,319,2773,757,2099,561,2466,2594
    dw 2804,1092,403,1026,1143,2150,2775,886,1722,1212,1874,1029,2110,2935,885,2154

section '.text' executable

; ax_ky_decp - RDI = polynomial, ESI = d.  Decompress every coefficient.
ax_ky_decp:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    xor r13d, r13d
.loop:
    movzx edi, word [rbx + r13*2]
    mov esi, r12d
    call ax_ky_decompress
    mov [rbx + r13*2], ax
    inc r13d
    cmp r13d, 256
    jb .loop
    pop r13
    pop r12
    pop rbx
    ret

; ax_ky_keygen - RDI = ek (1184 bytes), RSI = dk (2400), RDX = seed (64).
ax_ky_keygen:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 4032
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    ; G(d || 3) -> rho, sigma at 3584 / 3616
    xor ecx, ecx
.cpd:
    mov al, [r12 + rcx]
    mov [rsp + 3776 + rcx], al
    inc ecx
    cmp ecx, 32
    jb .cpd
    mov byte [rsp + 3808], 3
    lea rdi, [rsp + 3776]
    mov esi, 33
    lea rdx, [rsp + 3584]
    call sha3_512
    ; s_i = CBD(PRF(sigma, i)) in normal domain
    xor r13d, r13d
.ss:
    mov eax, r13d
    shl eax, 9
    lea rdi, [rsp + rax]
    lea rsi, [rsp + 3616]
    mov edx, r13d
    call ax_ky_prf
    inc r13d
    cmp r13d, 3
    jb .ss
    ; t_hat rows
    xor r13d, r13d
.row:
    ; e_i
    lea rdi, [rsp + 3072]
    lea rsi, [rsp + 3616]
    lea edx, [r13 + 3]
    call ax_ky_prf
    ; acc = 0
    lea rdi, [rsp + 1536]
    call ax_ky_zero
    xor r14d, r14d
.col:
    ; A_hat[i][j] = SampleNTT(rho || j || i), then InvNTT
    lea rdi, [rsp + 2048]
    lea rsi, [rsp + 3584]
    mov edx, r14d
    mov ecx, r13d
    call ax_ky_sample
    lea rdi, [rsp + 2048]
    call ax_ky_intt
    ; tmp = A * s_j
    lea rdi, [rsp + 2560]
    lea rsi, [rsp + 2048]
    mov eax, r14d
    shl eax, 9
    lea rdx, [rsp + rax]
    call ax_ky_pmul
    lea rdi, [rsp + 1536]
    mov rsi, rdi
    lea rdx, [rsp + 2560]
    call ax_ky_add
    inc r14d
    cmp r14d, 3
    jb .col
    ; acc += e_i
    lea rdi, [rsp + 1536]
    mov rsi, rdi
    lea rdx, [rsp + 3072]
    call ax_ky_add
    ; t_hat = NTT(acc)
    lea rdi, [rsp + 1536]
    call ax_ky_ntt
    ; ek row
    mov eax, r13d
    imul eax, eax, 384
    lea rdi, [rbx + rax]
    lea rsi, [rsp + 1536]
    mov edx, 12
    call ax_ky_enc
    inc r13d
    cmp r13d, 3
    jb .row
    ; ek = t_hat || rho
    lea rdi, [rbx + 1152]
    lea rsi, [rsp + 3584]
    mov ecx, 32
    rep movsb
    ; s_hat into dk
    xor r13d, r13d
.sh:
    lea rdi, [rsp + 2048]
    mov eax, r13d
    shl eax, 9
    lea rsi, [rsp + rax]
    call ax_ky_copy
    lea rdi, [rsp + 2048]
    call ax_ky_ntt
    mov eax, r13d
    imul eax, eax, 384
    lea rdi, [rbp + rax]
    lea rsi, [rsp + 2048]
    mov edx, 12
    call ax_ky_enc
    inc r13d
    cmp r13d, 3
    jb .sh
    ; dk = s_hat || ek || H(ek) || z
    lea rdi, [rbp + 1152]
    mov rsi, rbx
    mov ecx, 1184
    rep movsb
    lea rdi, [rbp + 1152]
    mov esi, 1184
    lea rdx, [rbp + 2336]
    call sha3_256
    lea rdi, [rbp + 2368]
    lea rsi, [r12 + 32]
    mov ecx, 32
    rep movsb
    add rsp, 4032
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; ax_ky_encrypt - RDI = ct (1088), RSI = ek (1184), RDX = m (32),
; RCX = r (32).  K-PKE.Encrypt.
ax_ky_encrypt:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 6272
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    ; y_i = CBD(PRF(r, i))
    xor r14d, r14d
.ys:
    mov eax, r14d
    shl eax, 9
    lea rdi, [rsp + rax]
    mov rsi, r13
    mov edx, r14d
    call ax_ky_prf
    inc r14d
    cmp r14d, 3
    jb .ys
    ; e1_i = CBD(PRF(r, 3+i))
    xor r14d, r14d
.e1:
    mov eax, r14d
    imul eax, eax, 512
    lea rdi, [rsp + 1536 + rax]
    mov rsi, r13
    lea edx, [r14 + 3]
    call ax_ky_prf
    inc r14d
    cmp r14d, 3
    jb .e1
    ; e2
    lea rdi, [rsp + 3072]
    mov rsi, r13
    mov edx, 6
    call ax_ky_prf
    ; u rows: A^T[i][j] = SampleNTT(rho || i || j)
    xor r14d, r14d
.urow:
    lea rdi, [rsp + 3584]
    call ax_ky_zero
    xor r15d, r15d
.ucol:
    lea rdi, [rsp + 4096]
    lea rsi, [rbp + 1152]
    mov edx, r14d
    mov ecx, r15d
    call ax_ky_sample
    lea rdi, [rsp + 4096]
    call ax_ky_intt
    lea rdi, [rsp + 4608]
    lea rsi, [rsp + 4096]
    mov eax, r15d
    shl eax, 9
    lea rdx, [rsp + rax]
    call ax_ky_pmul
    lea rdi, [rsp + 3584]
    mov rsi, rdi
    lea rdx, [rsp + 4608]
    call ax_ky_add
    inc r15d
    cmp r15d, 3
    jb .ucol
    ; acc += e1_i
    lea rdi, [rsp + 3584]
    mov rsi, rdi
    mov eax, r14d
    imul eax, eax, 512
    lea rdx, [rsp + 1536 + rax]
    call ax_ky_add
    ; ct u_i
    mov eax, r14d
    imul eax, eax, 320
    lea rdi, [rbx + rax]
    lea rsi, [rsp + 3584]
    mov edx, 10
    call ax_ky_enc_compress
    inc r14d
    cmp r14d, 3
    jb .urow
    ; v = sum t_normal[j]*y_j + e2 + Decompress1(m)
    lea rdi, [rsp + 3584]
    call ax_ky_zero
    xor r15d, r15d
.vcol:
    lea rdi, [rsp + 5120]
    mov eax, r15d
    imul eax, eax, 384
    lea rsi, [rbp + rax]
    mov edx, 12
    call ax_ky_dec
    lea rdi, [rsp + 5120]
    call ax_ky_intt
    lea rdi, [rsp + 4608]
    lea rsi, [rsp + 5120]
    mov eax, r15d
    shl eax, 9
    lea rdx, [rsp + rax]
    call ax_ky_pmul
    lea rdi, [rsp + 3584]
    mov rsi, rdi
    lea rdx, [rsp + 4608]
    call ax_ky_add
    inc r15d
    cmp r15d, 3
    jb .vcol
    lea rdi, [rsp + 3584]
    mov rsi, rdi
    lea rdx, [rsp + 3072]
    call ax_ky_add
    ; message polynomial at rsp+5632
    lea rdi, [rsp + 5632]
    mov rsi, r12
    mov edx, 1
    call ax_ky_dec
    lea rdi, [rsp + 5632]
    mov esi, 1
    call ax_ky_decp
    lea rdi, [rsp + 3584]
    mov rsi, rdi
    lea rdx, [rsp + 5632]
    call ax_ky_add
    lea rdi, [rbx + 960]
    lea rsi, [rsp + 3584]
    mov edx, 4
    call ax_ky_enc_compress
    add rsp, 6272
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

; mlkem768_keypair - FIPS 203 ML-KEM-768 key generation (deterministic).
; in:  RDI = ek (1184 bytes), RSI = dk (2400 bytes), RDX = seed64 (d || z)
; out: EAX = 0, or 1 on NULL arguments
mlkem768_keypair:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    jmp ax_ky_keygen
.err:
    mov eax, 1
    ret

; mlkem768_encaps - FIPS 203 Encaps_internal.
; in:  RDI = ct (1088 bytes), RSI = K (32 bytes), RDX = ek (1184),
;      RCX = m (32 bytes of randomness)
; out: EAX = 0, or 1 on NULL arguments
mlkem768_encaps:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    test rcx, rcx
    jz .err
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 256
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    ; m at 0, H(ek) at 32, G input at 64, G output at 128 (K, r)
    xor ecx, ecx
.cpm:
    mov al, [r13 + rcx]
    mov [rsp + rcx], al
    inc ecx
    cmp ecx, 32
    jb .cpm
    mov rdi, r12
    mov esi, 1184
    lea rdx, [rsp + 32]
    call sha3_256
    xor ecx, ecx
.cpin:
    mov al, [rsp + rcx]
    mov [rsp + 64 + rcx], al
    mov al, [rsp + 32 + rcx]
    mov [rsp + 96 + rcx], al
    inc ecx
    cmp ecx, 32
    jb .cpin
    lea rdi, [rsp + 64]
    mov esi, 64
    lea rdx, [rsp + 128]
    call sha3_512
    ; encrypt with the preserved m and r
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rsp]
    lea rcx, [rsp + 160]
    call ax_ky_encrypt
    mov rdi, rbp
    lea rsi, [rsp + 128]
    mov ecx, 32
    rep movsb
    add rsp, 256
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret
.err:
    mov eax, 1
    ret

; mlkem768_decaps - FIPS 203 Decaps with implicit rejection.
; in:  RDI = K (32 bytes), RSI = ct (1088 bytes), RDX = dk (2400 bytes)
; out: EAX = 0, or 1 on NULL arguments
mlkem768_decaps:
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    test rdx, rdx
    jz .err
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 6512
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    ; u_i = Decompress10(Decode10(ct + 320 i))
    xor r13d, r13d
.ur:
    mov eax, r13d
    imul eax, eax, 320
    lea rsi, [rbp + rax]
    mov eax, r13d
    shl eax, 9
    lea rdi, [rsp + rax]
    mov edx, 10
    call ax_ky_dec
    mov eax, r13d
    shl eax, 9
    lea rdi, [rsp + rax]
    mov esi, 10
    call ax_ky_decp
    inc r13d
    cmp r13d, 3
    jb .ur
    ; v
    lea rdi, [rsp + 1536]
    lea rsi, [rbp + 960]
    mov edx, 4
    call ax_ky_dec
    lea rdi, [rsp + 1536]
    mov esi, 4
    call ax_ky_decp
    ; acc = sum InvNTT(s_hat[j]) * u_j
    lea rdi, [rsp + 2048]
    call ax_ky_zero
    xor r14d, r14d
.sr:
    mov eax, r14d
    imul eax, eax, 384
    lea rsi, [r12 + rax]
    lea rdi, [rsp + 2560]
    mov edx, 12
    call ax_ky_dec
    lea rdi, [rsp + 2560]
    call ax_ky_intt
    lea rdi, [rsp + 3072]
    lea rsi, [rsp + 2560]
    mov eax, r14d
    shl eax, 9
    lea rdx, [rsp + rax]
    call ax_ky_pmul
    lea rdi, [rsp + 2048]
    mov rsi, rdi
    lea rdx, [rsp + 3072]
    call ax_ky_add
    inc r14d
    cmp r14d, 3
    jb .sr
    ; w = v - acc; m' = Encode1(Compress1(w))
    lea rdi, [rsp + 3584]
    lea rsi, [rsp + 1536]
    lea rdx, [rsp + 2048]
    call ax_ky_sub
    lea rdi, [rsp + 4096]
    lea rsi, [rsp + 3584]
    mov edx, 1
    call ax_ky_enc_compress
    ; (Kbar, r') = G(m' || H(ek)); ek = dk + 1152, h = dk + 2336
    lea rdi, [r12 + 1152]
    mov esi, 1184
    lea rdx, [rsp + 4128]
    call sha3_256
    xor ecx, ecx
.cpm:
    mov al, [rsp + 4096 + rcx]
    mov [rsp + 4160 + rcx], al
    inc ecx
    cmp ecx, 32
    jb .cpm
    xor ecx, ecx
.cph:
    mov al, [rsp + 4128 + rcx]
    mov [rsp + 4192 + rcx], al
    inc ecx
    cmp ecx, 32
    jb .cph
    lea rdi, [rsp + 4160]
    mov esi, 64
    lea rdx, [rsp + 4160]
    call sha3_512
    ; c' = Encrypt(ek, m', r')
    lea rdi, [rsp + 4224]
    lea rsi, [r12 + 1152]
    lea rdx, [rsp + 4096]
    lea rcx, [rsp + 4192]
    call ax_ky_encrypt
    ; compare
    lea rdi, [rsp + 4224]
    mov rsi, rbp
    mov edx, 1088
    call ax_memcmp
    test eax, eax
    jnz .reject
    mov rdi, rbx
    lea rsi, [rsp + 4160]
    mov ecx, 32
    rep movsb
    xor eax, eax
    jmp .ret
.reject:
    ; K = SHAKE256(z || c, 32)
    lea rdi, [rsp + 5312]
    lea rsi, [r12 + 2368]
    mov ecx, 32
    rep movsb
    lea rdi, [rsp + 5344]
    mov rsi, rbp
    mov ecx, 1088
    rep movsb
    mov rdi, rbx
    mov esi, 32
    lea rdx, [rsp + 5312]
    mov ecx, 1120
    call shake256
    xor eax, eax
.ret:
    add rsp, 6512
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.err:
    mov eax, 1
    ret

; ------------------------------------------------------------- Argon2id ---
; Params block: u32 time_cost, u32 memory_kib, u32 parallelism, u32 taglen.
; Static workspace is limited to 1 MiB (memory_kib <= 1024).

; BlaMka G on 16 words at RDI with fixed indices.
macro ARG_G a, b, c, d {
    mov rax, [rdi + a*8]
    mov r8d, [rdi + b*8]
    mov r9d, eax
    imul r9, r8
    add r9, r9
    add rax, [rdi + b*8]
    add rax, r9
    mov [rdi + a*8], rax
    mov rax, [rdi + d*8]
    xor rax, [rdi + a*8]
    ror rax, 32
    mov [rdi + d*8], rax
    mov rax, [rdi + c*8]
    mov r8d, [rdi + d*8]
    mov r9d, eax
    imul r9, r8
    add r9, r9
    add rax, [rdi + d*8]
    add rax, r9
    mov [rdi + c*8], rax
    mov rax, [rdi + b*8]
    xor rax, [rdi + c*8]
    ror rax, 24
    mov [rdi + b*8], rax
    mov rax, [rdi + a*8]
    mov r8d, [rdi + b*8]
    mov r9d, eax
    imul r9, r8
    add r9, r9
    add rax, [rdi + b*8]
    add rax, r9
    mov [rdi + a*8], rax
    mov rax, [rdi + d*8]
    xor rax, [rdi + a*8]
    ror rax, 16
    mov [rdi + d*8], rax
    mov rax, [rdi + c*8]
    mov r8d, [rdi + d*8]
    mov r9d, eax
    imul r9, r8
    add r9, r9
    add rax, [rdi + d*8]
    add rax, r9
    mov [rdi + c*8], rax
    mov rax, [rdi + b*8]
    xor rax, [rdi + c*8]
    ror rax, 63
    mov [rdi + b*8], rax
}

; ax_arg_round - RDI = 16 consecutive u64.
ax_arg_round:
    ARG_G 0, 4, 8, 12
    ARG_G 1, 5, 9, 13
    ARG_G 2, 6, 10, 14
    ARG_G 3, 7, 11, 15
    ARG_G 0, 5, 10, 15
    ARG_G 1, 6, 11, 12
    ARG_G 2, 7, 8, 13
    ARG_G 3, 4, 9, 14
    ret

; ax_arg_fill_block - RDI = prev, RSI = ref, RDX = next in/out,
; ECX = with_xor (1 when pass > 0).
ax_arg_fill_block:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 2192
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13d, ecx
    xor r14d, r14d
.xor:
    mov rax, [rbx + r14*8]
    xor rax, [rbp + r14*8]
    mov [rsp + r14*8], rax
    test r13d, r13d
    jz .nox
    xor rax, [r12 + r14*8]
.nox:
    mov [rsp + 1024 + r14*8], rax
    inc r14d
    cmp r14d, 128
    jb .xor
    xor r14d, r14d
.row:
    mov rdi, rsp
    mov eax, r14d
    shl eax, 7
    add rdi, rax
    call ax_arg_round
    inc r14d
    cmp r14d, 8
    jb .row
    xor r14d, r14d
.col:
    xor r15d, r15d
.gather:
    lea eax, [r14d + r14d]
    mov ecx, r15d
    shl ecx, 4
    add eax, ecx
    mov rax, [rsp + rax*8]
    mov ecx, r15d
    shl ecx, 4
    mov [rsp + 2048 + rcx], rax
    lea eax, [r14d + r14d + 1]
    mov ecx, r15d
    shl ecx, 4
    add eax, ecx
    mov rax, [rsp + rax*8]
    mov ecx, r15d
    shl ecx, 4
    mov [rsp + 2048 + rcx + 8], rax
    inc r15d
    cmp r15d, 8
    jb .gather
    lea rdi, [rsp + 2048]
    call ax_arg_round
    xor r15d, r15d
.scatter:
    lea eax, [r14d + r14d]
    mov ecx, r15d
    shl ecx, 4
    add eax, ecx
    mov ecx, r15d
    shl ecx, 4
    mov rdx, [rsp + 2048 + rcx]
    mov [rsp + rax*8], rdx
    lea eax, [r14d + r14d + 1]
    mov ecx, r15d
    shl ecx, 4
    add eax, ecx
    mov ecx, r15d
    shl ecx, 4
    mov rdx, [rsp + 2048 + rcx + 8]
    mov [rsp + rax*8], rdx
    inc r15d
    cmp r15d, 8
    jb .scatter
    inc r14d
    cmp r14d, 8
    jb .col
    xor r14d, r14d
.out:
    mov rax, [rsp + 1024 + r14*8]
    xor rax, [rsp + r14*8]
    mov [r12 + r14*8], rax
    inc r14d
    cmp r14d, 128
    jb .out
    add rsp, 2192
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_arg_next_addr - RDI = address block, RSI = input block, RDX = zero block.
ax_arg_next_addr:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    inc qword [rbp + 48]
    mov rdi, r12
    mov rsi, rbp
    mov rdx, rbx
    xor ecx, ecx
    call ax_arg_fill_block
    mov rdi, r12
    mov rsi, rbx
    mov rdx, rbx
    xor ecx, ecx
    call ax_arg_fill_block
    pop r12
    pop rbp
    pop rbx
    ret

; ax_arg_fill_segment - RDI = memory, ESI = pass, EDX = slice, ECX = lane,
; R8D = lane_length, R9D = segment_length; stack: lanes, m_blocks, passes.
ax_arg_fill_segment:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 3120
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov r14d, ecx
    mov r15d, r8d
    mov [rsp + 3072], r9d
    mov eax, [rsp + 3120 + 56]
    mov [rsp + 3076], eax
    mov eax, [rsp + 3120 + 64]
    mov [rsp + 3080], eax
    mov eax, [rsp + 3120 + 72]
    mov [rsp + 3116], eax
    xor eax, eax
    xor ecx, ecx
.z:
    mov [rsp + 2048 + rcx*8], rax
    inc ecx
    cmp ecx, 128
    jb .z
    mov byte [rsp + 3112], 0
    test r12d, r12d
    jnz .dep
    cmp r13d, 2
    jae .dep
    mov byte [rsp + 3112], 1
.dep:
    cmp byte [rsp + 3112], 0
    je .after_init
    xor ecx, ecx
.zi:
    mov qword [rsp + rcx*8], 0
    inc ecx
    cmp ecx, 128
    jb .zi
    mov eax, r12d
    mov [rsp + 0], rax
    mov eax, r14d
    mov [rsp + 8], rax
    mov eax, r13d
    mov [rsp + 16], rax
    mov eax, [rsp + 3080]
    mov [rsp + 24], rax
    mov eax, [rsp + 3116]
    mov [rsp + 32], rax
    mov qword [rsp + 40], 2
    mov qword [rsp + 48], 0
    test r12d, r12d
    jnz .after_init
    test r13d, r13d
    jnz .after_init
    lea rdi, [rsp + 1024]
    lea rsi, [rsp + 0]
    lea rdx, [rsp + 2048]
    call ax_arg_next_addr
.after_init:
    xor r8d, r8d
    test r12d, r12d
    jnz .start_done
    test r13d, r13d
    jnz .start_done
    mov r8d, 2
.start_done:
.L:
    cmp r8d, [rsp + 3072]
    jae .done
    mov eax, r14d
    imul eax, r15d
    mov ecx, r13d
    imul ecx, [rsp + 3072]
    add eax, ecx
    add eax, r8d
    mov [rsp + 3084], eax
    lea eax, [rax - 1]
    mov ecx, [rsp + 3084]
    xor edx, edx
    mov eax, ecx
    div r15d
    test edx, edx
    jnz .prev_norm
    mov eax, [rsp + 3084]
    add eax, r15d
    dec eax
    jmp .prev_ok
.prev_norm:
    mov eax, [rsp + 3084]
    dec eax
.prev_ok:
    mov [rsp + 3088], eax
    cmp byte [rsp + 3112], 0
    je .dep_rand
    mov eax, r8d
    and eax, 127
    test eax, eax
    jnz .addr_ready
    lea rdi, [rsp + 1024]
    lea rsi, [rsp + 0]
    lea rdx, [rsp + 2048]
    push r8
    call ax_arg_next_addr
    pop r8
.addr_ready:
    mov eax, r8d
    and eax, 127
    mov rax, [rsp + 1024 + rax*8]
    jmp .have_rand
.dep_rand:
    mov eax, [rsp + 3088]
    shl rax, 10
    mov rax, [rbx + rax]
.have_rand:
    mov [rsp + 3096], rax
    shr rax, 32
    xor edx, edx
    mov ecx, [rsp + 3076]
    div rcx
    mov r10d, edx
    test r12d, r12d
    jnz .lane_ok
    test r13d, r13d
    jnz .lane_ok
    mov r10d, r14d
.lane_ok:
    mov [rsp + 3100], r10d
    test r12d, r12d
    jnz .p1
    test r13d, r13d
    jnz .p0s
    mov eax, r8d
    dec eax
    jmp .area_done
.p0s:
    mov eax, r13d
    imul eax, [rsp + 3072]
    cmp r10d, r14d
    jne .p0s_other
    add eax, r8d
    dec eax
    jmp .area_done
.p0s_other:
    test r8d, r8d
    jz .p0s_dec
    jmp .area_done
.p0s_dec:
    dec eax
    jmp .area_done
.p1:
    mov eax, r15d
    sub eax, [rsp + 3072]
    cmp r10d, r14d
    jne .p1_other
    add eax, r8d
    dec eax
    jmp .area_done
.p1_other:
    test r8d, r8d
    jz .p1_dec
    jmp .area_done
.p1_dec:
    dec eax
.area_done:
    mov [rsp + 3092], eax
    mov eax, [rsp + 3096]
    mov rax, rax
    imul rax, rax
    shr rax, 32
    mov ecx, [rsp + 3092]
    imul rax, rcx
    shr rax, 32
    mov ecx, [rsp + 3092]
    dec ecx
    sub ecx, eax
    xor eax, eax
    test r12d, r12d
    jz .rel_done
    cmp r13d, 3
    je .rel_done
    mov eax, r13d
    inc eax
    imul eax, [rsp + 3072]
.rel_done:
    add ecx, eax
    mov eax, ecx
    xor edx, edx
    div r15d
    mov r11d, edx
    mov eax, r10d
    imul eax, r15d
    add eax, r11d
    mov [rsp + 3104], eax
    mov eax, [rsp + 3088]
    shl rax, 10
    lea rdi, [rbx + rax]
    mov eax, [rsp + 3104]
    shl rax, 10
    lea rsi, [rbx + rax]
    mov eax, [rsp + 3084]
    shl rax, 10
    lea rdx, [rbx + rax]
    xor ecx, ecx
    test r12d, r12d
    jz .noxor
    mov ecx, 1
.noxor:
    push r8
    call ax_arg_fill_block
    pop r8
    inc r8d
    jmp .L
.done:
    add rsp, 3120
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_arg_fill - RDI = memory, ESI = passes, EDX = lanes, ECX = m_blocks.
ax_arg_fill:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov r14d, ecx
    mov eax, r14d
    xor edx, edx
    div r13d
    mov r15d, eax
    shr eax, 2
    mov [rsp + 32], eax
    mov dword [rsp + 48], 0
    mov dword [rsp + 52], 0
    mov dword [rsp + 56], 0
.pass:
    mov dword [rsp + 48], 0
.slice:
    mov dword [rsp + 52], 0
.lane:
    mov rdi, rbx
    mov esi, [rsp + 56]
    mov edx, [rsp + 48]
    mov ecx, [rsp + 52]
    mov r8d, r15d
    mov r9d, [rsp + 32]
    push r12
    push r14
    push r13
    call ax_arg_fill_segment
    add rsp, 24
    inc dword [rsp + 52]
    mov eax, [rsp + 52]
    cmp eax, r13d
    jb .lane
    inc dword [rsp + 48]
    cmp dword [rsp + 48], 4
    jb .slice
    inc dword [rsp + 56]
    mov eax, [rsp + 56]
    cmp eax, r12d
    jb .pass
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ax_arg_blake2b_long - RDI = out, RSI = outlen, RDX = in, RCX = inlen.
ax_arg_blake2b_long:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 384
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov eax, ebp
    mov [rsp + 300], eax
    mov rdi, rsp
    mov esi, ebp
    cmp esi, 64
    jbe .init_ok
    mov esi, 64
.init_ok:
    call ax_blake2b_init
    mov rdi, rsp
    lea rsi, [rsp + 300]
    mov edx, 4
    call ax_blake2b_update
    mov rdi, rsp
    mov rsi, r12
    mov rdx, r13
    call ax_blake2b_update
    mov rdi, rsp
    lea rsi, [rsp + 320]
    call ax_blake2b_final
    cmp rbp, 64
    ja .long
    ; short: H^outlen(LE32||in) already at 320..383
    mov rdi, rbx
    lea rsi, [rsp + 320]
    mov rcx, rbp
    rep movsb
    xor eax, eax
    jmp .ret
.long:
    ; output first 32 bytes of V1
    mov rdi, rbx
    lea rsi, [rsp + 320]
    mov ecx, 32
    rep movsb
    add rbx, 32
    mov r14, rbp
    sub r14, 32
.loop:
    cmp r14, 64
    jbe .last
    mov rdi, rsp
    mov esi, 64
    call ax_blake2b_init
    mov rdi, rsp
    lea rsi, [rsp + 320]
    mov edx, 64
    call ax_blake2b_update
    mov rdi, rsp
    lea rsi, [rsp + 320]
    call ax_blake2b_final
    mov rdi, rbx
    lea rsi, [rsp + 320]
    mov ecx, 32
    rep movsb
    add rbx, 32
    sub r14, 32
    jmp .loop
.last:
    mov rdi, rsp
    mov esi, r14d
    call ax_blake2b_init
    mov rdi, rsp
    lea rsi, [rsp + 320]
    mov edx, 64
    call ax_blake2b_update
    mov rdi, rsp
    mov rsi, rbx
    call ax_blake2b_final
    xor eax, eax
.ret:
    add rsp, 384
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; argon2id_workspace_size - bytes required for the given params.
; in: RDI = params {u32 time, u32 memory_kib, u32 parallelism, u32 taglen}
; out: RAX = bytes, or 0 for an unusable parameter set
argon2id_workspace_size:
    test rdi, rdi
    jz .zero
    mov ecx, [rdi + 8]
    test ecx, ecx
    jz .zero
    cmp ecx, 8
    ja .zero
    mov r8d, ecx
    shl r8d, 2               ; 4p
    mov eax, [rdi + 4]       ; memory_kib
    xor edx, edx
    div r8d
    imul eax, r8d            ; m'
    mov ecx, [rdi + 8]
    shl ecx, 3               ; 8p
    cmp eax, ecx
    jb .zero
    mov eax, eax             ; zero-extend block count
    shl rax, 10
    ret
.zero:
    xor eax, eax
    ret

; argon2id_hash - RFC 9106 Argon2id.
; in:  RDI = out, RSI = outlen, RDX = password, RCX = pwlen, R8 = salt,
;      R9 = saltlen, [rsp+8] = params {u32 time, u32 memory_kib,
;      u32 parallelism, u32 taglen}
; out: EAX = 0, or 1 invalid args, 2 memory limit exceeded
argon2id_hash:
    mov r10, [rsp + 8]
    test rdi, rdi
    jz .bad0
    test r8, r8
    jz .bad0
    test r10, r10
    jz .bad0
    cmp r9, 8
    jb .bad0
    mov rax, 0xffffffff
    cmp r9, rax
    ja .bad0
    mov r11d, [r10 + 12]
    cmp r11d, 4
    jb .bad0
    cmp r11d, esi
    ja .bad0
    mov eax, [r10 + 8]
    test eax, eax
    jz .bad0
    cmp eax, 8
    ja .bad0
    mov eax, [r10 + 4]
    cmp eax, 1024
    ja .bad2
    mov eax, [r10]
    test eax, eax
    jz .bad0
    cmp eax, 64
    ja .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 2304
    mov rax, [rsp + 2368]
    mov [rsp + 2128], rax    ; workspace
    mov rax, [rsp + 2376]
    mov [rsp + 2136], rax    ; workspace bytes
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov [rsp + 2100], r10
    ; values
    mov eax, [r10 + 0]
    mov [rsp + 2104], eax          ; t
    mov eax, [r10 + 4]
    mov [rsp + 2108], eax          ; m
    mov eax, [r10 + 8]
    mov [rsp + 2112], eax          ; p
    mov eax, [r10 + 12]
    mov [rsp + 2116], eax          ; taglen
    ; m' = 4*p*floor(m/(4p))
    mov eax, [rsp + 2112]
    shl eax, 2
    mov ecx, eax
    mov eax, [rsp + 2108]
    xor edx, edx
    div ecx
    imul eax, ecx
    mov [rsp + 2120], eax          ; m_blocks
    ; reject if m' < 8p
    mov ecx, [rsp + 2112]
    shl ecx, 3
    cmp eax, ecx
    jb .bad
    ; caller workspace must hold m' 1 KiB blocks
    mov edx, eax
    shl rdx, 10
    cmp qword [rsp + 2136], rdx
    jb .cap
    cmp qword [rsp + 2128], 0
    je .cap
    ; H0
    lea rdi, [rsp + 0]
    mov esi, 64
    call ax_blake2b_init
    mov eax, [rsp + 2112]
    mov [rsp + 2200], eax
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    mov eax, [rsp + 2116]
    mov [rsp + 2200], eax
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    mov eax, [rsp + 2108]
    mov [rsp + 2200], eax
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    mov eax, [rsp + 2104]
    mov [rsp + 2200], eax
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    mov dword [rsp + 2200], 0x13
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    mov dword [rsp + 2200], 2
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    mov [rsp + 2200], r13d
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    lea rdi, [rsp + 0]
    mov rsi, r12
    mov rdx, r13
    call ax_blake2b_update
    mov [rsp + 2200], r15d
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    lea rdi, [rsp + 0]
    mov rsi, r14
    mov rdx, r15
    call ax_blake2b_update
    mov dword [rsp + 2200], 0
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    lea rdi, [rsp + 0]
    lea rsi, [rsp + 2200]
    mov edx, 4
    call ax_blake2b_update
    mov rdi, rsp
    lea rsi, [rsp + 64]
    call ax_blake2b_final
    ; initial blocks
    mov r10d, [rsp + 2112]         ; p
    mov r11d, [rsp + 2120]
    xor edx, edx
    mov eax, r11d
    div r10d
    mov [rsp + 2124], eax          ; lane length
    xor r15d, r15d                 ; lane
.init:
    cmp r15d, [rsp + 2112]
    jae .init_done
    mov eax, r15d
    imul eax, [rsp + 2124]
    shl rax, 10
    lea r12, [rax]
    add r12, [rsp + 2128]
    ; index 0
    mov eax, 0
    mov [rsp + 2144], eax
    mov [rsp + 2148], r15d
    lea rdi, [rsp + 2152]
    lea rsi, [rsp + 64]
    mov ecx, 64
    rep movsb
    lea rdi, [rsp + 2152 + 64]
    lea rsi, [rsp + 2144]
    mov ecx, 8
    rep movsb
    mov rdi, r12
    mov esi, 1024
    lea rdx, [rsp + 2152]
    mov ecx, 72
    call ax_arg_blake2b_long
    ; index 1
    mov dword [rsp + 2144], 1
    mov [rsp + 2148], r15d
    lea rdi, [rsp + 2152]
    lea rsi, [rsp + 64]
    mov ecx, 64
    rep movsb
    lea rdi, [rsp + 2152 + 64]
    lea rsi, [rsp + 2144]
    mov ecx, 8
    rep movsb
    lea rdi, [r12 + 1024]
    mov esi, 1024
    lea rdx, [rsp + 2152]
    mov ecx, 72
    call ax_arg_blake2b_long
    inc r15d
    jmp .init
.init_done:
    ; fill memory
    mov rdi, [rsp + 2128]
    mov esi, [rsp + 2104]
    mov edx, [rsp + 2112]
    mov ecx, [rsp + 2120]
    call ax_arg_fill
    ; C = XOR of last blocks
    mov r12d, [rsp + 2120]
    mov eax, [rsp + 2112]
    mov r13d, r12d
    xor edx, edx
    mov eax, r13d
    div dword [rsp + 2112]
    mov r13d, eax
    mov r14d, [rsp + 2112]
    xor r15d, r15d
    ; lane 0 last block -> rsp+1024
    mov eax, r13d
    dec eax
    shl rax, 10
    mov rsi, [rsp + 2128]
    add rsi, rax
    lea rdi, [rsp + 1024]
    mov ecx, 128
    rep movsq
    mov r15d, 1
.xorl:
    cmp r15d, r14d
    jae .tag
    mov eax, r15d
    imul eax, r13d
    add eax, r13d
    dec eax
    shl rax, 10
    mov rsi, [rsp + 2128]
    add rsi, rax
    xor ecx, ecx
.xorw:
    mov rax, [rsi + rcx*8]
    xor [rsp + 1024 + rcx*8], rax
    inc ecx
    cmp ecx, 128
    jb .xorw
    inc r15d
    jmp .xorl
.tag:
    mov rdi, rbx
    mov esi, [rsp + 2116]
    lea rdx, [rsp + 1024]
    mov ecx, 1024
    call ax_arg_blake2b_long
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
    jmp .ret
.cap:
    mov eax, 2
    jmp .ret
.ret:
    add rsp, 2304
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad2:
    mov eax, 2
    ret
.bad0:
    mov eax, 1
    ret
