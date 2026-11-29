; siphash.asm - SipHash-2-4 message authentication.
;
; Moved from crypto.asm so hash-table and network consumers share one
; implementation. Contract is in siphash.inc.

format ELF64
use64

include 'siphash.inc'

section '.text' executable

public crypto_siphash24

; ------------------------------------------------------------- SipHash-2-4 ---

; SipRound on R8..R11 (v0..v3).  Clobbers flags only.
macro SIPROUND {
    add r8, r9
    rol r9, 13
    xor r9, r8
    rol r8, 32
    add r10, r11
    rol r11, 16
    xor r11, r10
    add r8, r11
    rol r11, 21
    xor r11, r8
    add r10, r9
    rol r9, 17
    xor r9, r10
    rol r10, 32
}

; crypto_siphash24 - SipHash-2-4 with a 128-bit key.
; in:  RDI = key (16 bytes), RSI = message (may be NULL iff len == 0),
;      RDX = length in bytes
; out: RAX = 64-bit tag
; clobbers: RAX, RCX, RDX, RSI, RDI, R8-R11.  RBX/R12-R15 preserved.
crypto_siphash24:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, [rdi]
    mov r13, [rdi + 8]
    mov r8, r12
    mov rax, 0x736f6d6570736575
    xor r8, rax
    mov r9, r13
    mov rax, 0x646f72616e646f6d
    xor r9, rax
    mov r10, r12
    mov rax, 0x6c7967656e657261
    xor r10, rax
    mov r11, r13
    mov rax, 0x7465646279746573
    xor r11, rax
    mov r14, rsi
    mov r15, rdx
    mov rbx, rdx
.blocks:
    cmp rbx, 8
    jb .tail
    mov rax, [r14]
    xor r11, rax
    SIPROUND
    SIPROUND
    xor r8, rax
    add r14, 8
    sub rbx, 8
    jmp .blocks
.tail:
    xor rax, rax
    mov rdi, rbx
.recl:
    test rdi, rdi
    jz .last
    shl rax, 8
    dec rdi
    movzx rcx, byte [r14 + rdi]
    or rax, rcx
    jmp .recl
.last:
    mov rcx, r15
    and ecx, 0xff
    shl rcx, 56
    or rax, rcx
    xor r11, rax
    SIPROUND
    SIPROUND
    xor r8, rax
    xor r10, 0xff
    SIPROUND
    SIPROUND
    SIPROUND
    SIPROUND
    mov rax, r8
    xor rax, r9
    xor rax, r10
    xor rax, r11
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

