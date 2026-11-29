; hmac.asm - HMAC-SHA256/512 and HKDF-SHA256.
;
; Moved from crypto.asm so transport, DRBG and key derivation share one
; implementation. Public entry points and context sizes are in hmac.inc.

format ELF64
use64

include 'sha256.inc'
include 'sha512.inc'
include 'hmac.inc'

extrn crypto_sha256
extrn crypto_sha256_init
extrn crypto_sha256_update
extrn crypto_sha256_final
extrn crypto_sha512
extrn crypto_sha512_init
extrn crypto_sha512_update
extrn crypto_sha512_final

section '.text' executable

public crypto_hmac_sha256
public crypto_hmac_sha512
public crypto_hkdf_extract_sha256
public crypto_hkdf_expand_sha256
public crypto_hmac_sha256_init
public crypto_hmac_sha256_update
public crypto_hmac_sha256_final

; ------------------------------------------------------- HMAC-SHA256/512 ---

; crypto_hmac_sha256_init - internal, prepare an HMAC-SHA256 context.
; in:  RDI = context (240 bytes), RSI = key, RDX = key length
; out: EAX = 0 or 1
crypto_hmac_sha256_init:
    push rbx
    push r12
    push r13
    push r14
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .nokey
    test rsi, rsi
    jz .err
.nokey:
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rdi, [rbx + HMAC256_IPAD]
    xor eax, eax
    mov ecx, 64
    rep stosb
    test r13, r13
    jz .pads
    cmp r13, 64
    ja .hashkey
    lea rdi, [rbx + HMAC256_IPAD]
    mov rsi, r12
    mov rcx, r13
    rep movsb
    jmp .pads
.hashkey:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbx + HMAC256_IPAD]
    mov ecx, 0               ; HMAC / HKDF: short messages, the portable kernel
    call crypto_sha256
    test eax, eax
    jnz .err
.pads:
    xor ecx, ecx
.mix:
    mov al, [rbx + HMAC256_IPAD + rcx]
    mov dl, al
    xor al, 0x36
    mov [rbx + HMAC256_IPAD + rcx], al
    xor dl, 0x5c
    mov [rbx + HMAC256_OPAD + rcx], dl
    inc ecx
    cmp ecx, 64
    jb .mix
    lea rdi, [rbx + HMAC256_INNER]
    mov esi, 0               ; HMAC / HKDF: short messages, the portable kernel
    call crypto_sha256_init
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC256_INNER]
    lea rsi, [rbx + HMAC256_IPAD]
    mov edx, 64
    call crypto_sha256_update
    test eax, eax
    jnz .err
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

; crypto_hmac_sha256_update - internal.
; in:  RDI = context, RSI = data, RDX = length
; out: EAX = 0 or 1
crypto_hmac_sha256_update:
    test rdi, rdi
    jz .err
    add rdi, HMAC256_INNER
    jmp crypto_sha256_update
.err:
    mov eax, 1
    ret

; crypto_hmac_sha256_final - internal.
; in:  RDI = context, RSI = output (32 bytes)
; out: EAX = 0 or 1
crypto_hmac_sha256_final:
    push rbx
    push r12
    sub rsp, 40
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rbx + HMAC256_INNER]
    mov rsi, rsp
    call crypto_sha256_final
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC256_INNER]
    mov esi, 0               ; HMAC / HKDF: short messages, the portable kernel
    call crypto_sha256_init
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC256_INNER]
    lea rsi, [rbx + HMAC256_OPAD]
    mov edx, 64
    call crypto_sha256_update
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC256_INNER]
    mov rsi, rsp
    mov edx, 32
    call crypto_sha256_update
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC256_INNER]
    mov rsi, r12
    call crypto_sha256_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, 40
    pop r12
    pop rbx
    ret

; crypto_hmac_sha256 - one-shot HMAC-SHA256.
; in:  RDI = key, RSI = key length, RDX = message, RCX = message length,
;      R8 = output (32 bytes)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: caller-saved registers used by the hash.  RBX/RBP/R12-R15 preserved.
crypto_hmac_sha256:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, HMAC256_SIZE + 8
    test r8, r8
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    call crypto_hmac_sha256_init
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r13
    mov rdx, r14
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r15
    call crypto_hmac_sha256_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, HMAC256_SIZE + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; hmac_sha512_init - internal.
; in:  RDI = context (464 bytes), RSI = key, RDX = key length
; out: EAX = 0 or 1
hmac_sha512_init:
    push rbx
    push r12
    push r13
    push r14
    test rdi, rdi
    jz .err
    test rdx, rdx
    jz .nokey
    test rsi, rsi
    jz .err
.nokey:
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rdi, [rbx + HMAC512_IPAD]
    xor eax, eax
    mov ecx, 128
    rep stosb
    test r13, r13
    jz .pads
    cmp r13, 128
    ja .hashkey
    lea rdi, [rbx + HMAC512_IPAD]
    mov rsi, r12
    mov rcx, r13
    rep movsb
    jmp .pads
.hashkey:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbx + HMAC512_IPAD]
    call crypto_sha512
    test eax, eax
    jnz .err
.pads:
    xor ecx, ecx
.mix:
    mov al, [rbx + HMAC512_IPAD + rcx]
    mov dl, al
    xor al, 0x36
    mov [rbx + HMAC512_IPAD + rcx], al
    xor dl, 0x5c
    mov [rbx + HMAC512_OPAD + rcx], dl
    inc ecx
    cmp ecx, 128
    jb .mix
    lea rdi, [rbx + HMAC512_INNER]
    call crypto_sha512_init
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC512_INNER]
    lea rsi, [rbx + HMAC512_IPAD]
    mov edx, 128
    call crypto_sha512_update
    test eax, eax
    jnz .err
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

; hmac_sha512_update - internal.
hmac_sha512_update:
    test rdi, rdi
    jz .err
    add rdi, HMAC512_INNER
    jmp crypto_sha512_update
.err:
    mov eax, 1
    ret

; hmac_sha512_final - internal.
; in:  RDI = context, RSI = output (64 bytes)
hmac_sha512_final:
    push rbx
    push r12
    sub rsp, 72
    test rdi, rdi
    jz .err
    test rsi, rsi
    jz .err
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rbx + HMAC512_INNER]
    mov rsi, rsp
    call crypto_sha512_final
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC512_INNER]
    call crypto_sha512_init
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC512_INNER]
    lea rsi, [rbx + HMAC512_OPAD]
    mov edx, 128
    call crypto_sha512_update
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC512_INNER]
    mov rsi, rsp
    mov edx, 64
    call crypto_sha512_update
    test eax, eax
    jnz .err
    lea rdi, [rbx + HMAC512_INNER]
    mov rsi, r12
    call crypto_sha512_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, 72
    pop r12
    pop rbx
    ret

; crypto_hmac_sha512 - one-shot HMAC-SHA512.
; in:  RDI = key, RSI = key length, RDX = message, RCX = message length,
;      R8 = output (64 bytes)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: caller-saved registers used by the hash.  RBX/RBP/R12-R15 preserved.
crypto_hmac_sha512:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, HMAC512_SIZE + 8
    test r8, r8
    jz .err
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    call hmac_sha512_init
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r13
    mov rdx, r14
    call hmac_sha512_update
    test eax, eax
    jnz .err
    mov rdi, rsp
    mov rsi, r15
    call hmac_sha512_final
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, HMAC512_SIZE + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------------- HKDF ---

; crypto_hkdf_extract_sha256 - RFC 5869 extract.
; in:  RDI = salt, RSI = salt length, RDX = IKM, RCX = IKM length,
;      R8 = PRK output (32 bytes)
; out: EAX = 0, or 1 on invalid arguments.  A NULL/empty salt is treated as
;      HashLen zero bytes, which is exactly HMAC with an empty key.
; clobbers: as crypto_hmac_sha256.
crypto_hkdf_extract_sha256:
    jmp crypto_hmac_sha256

; crypto_hkdf_expand_sha256 - RFC 5869 expand.
; in:  RDI = PRK, RSI = PRK length, RDX = info, RCX = info length,
;      R8 = output, R9 = output length (<= 255*32)
; out: EAX = 0, or 1 on invalid arguments
; clobbers: RAX, RCX, RDX, RSI, RDI, R8-R11.  RBX/RBP/R12-R15 preserved.
crypto_hkdf_expand_sha256:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 288
    cmp r9, 255*32
    ja .err
    test r9, r9
    jz .nz
    test r8, r8
    jz .err
.nz:
    test rcx, rcx
    jz .noinfo
    test rdx, rdx
    jz .err
.noinfo:
    test rsi, rsi
    jz .noprk
    test rdi, rdi
    jz .err
.noprk:
    mov rbx, r8
    mov r12, r9
    mov r13, rdx
    mov r14, rcx
    mov r15, rdi
    mov rbp, rsi
    mov byte [rsp + 272], 1
.loop:
    test r12, r12
    jz .ok
    mov rdi, rsp
    mov rsi, r15
    mov rdx, rbp
    call crypto_hmac_sha256_init
    test eax, eax
    jnz .err
    cmp byte [rsp + 272], 1
    je .no_t
    mov rdi, rsp
    lea rsi, [rsp + 240]
    mov edx, 32
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
.no_t:
    test r14, r14
    jz .no_info
    mov rdi, rsp
    mov rsi, r13
    mov rdx, r14
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
.no_info:
    mov rdi, rsp
    lea rsi, [rsp + 272]
    mov edx, 1
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    mov rdi, rsp
    lea rsi, [rsp + 240]
    call crypto_hmac_sha256_final
    test eax, eax
    jnz .err
    mov edx, 32
    cmp r12, rdx
    jae .full
    mov rdx, r12
.full:
    mov rdi, rbx
    lea rsi, [rsp + 240]
    mov rcx, rdx
    rep movsb
    add rbx, rdx
    sub r12, rdx
    inc byte [rsp + 272]
    jmp .loop
.ok:
    xor eax, eax
    jmp .ret
.err:
    mov eax, 1
.ret:
    add rsp, 288
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.text' executable

