; constant_time.asm - branch-free selection, comparison and copying helpers.
;
; Moved from crypto.asm so every cryptographic consumer shares one
; implementation. Public contracts are in constant_time.inc.

format ELF64
use64

section '.text' executable

public crypto_ct_select64
public crypto_ct_memcmp
public crypto_ct_copy_if
public crypto_ct_zero

; ------------------------------------------------------- constant helpers ---

; crypto_ct_select64 - branch-free 64-bit select.
; in:  RDI = mask (0 => choose b, -1 => choose a), RSI = a, RDX = b
; out: RAX = mask ? a : b
; clobbers: none.  Constant time.
crypto_ct_select64:
    mov rax, rsi
    xor rax, rdx
    and rax, rdi
    xor rax, rdx
    ret

; crypto_ct_memcmp - constant-time buffer comparison.
; in:  RDI = a, RSI = b, RDX = len
; out: EAX = 0 equal, 1 different
; clobbers: RAX, RCX, R8.  Time depends only on len.
crypto_ct_memcmp:
    xor r8d, r8d
    xor ecx, ecx
.loop:
    test rdx, rdx
    jz .done
    mov al, [rdi + rcx]
    xor al, [rsi + rcx]
    or r8b, al
    inc rcx
    dec rdx
    jmp .loop
.done:
    xor eax, eax
    test r8b, r8b
    setnz al
    ret

; crypto_ct_copy_if - copy only when mask is all ones, branch-free.
; in:  RDI = dst, RSI = src, RDX = len, RCX = mask (0 or -1)
; out: RAX = 0; dst is updated iff mask != 0.  src is always read.
; clobbers: RAX, RCX, R8, R9.  Constant time.
crypto_ct_copy_if:
    xor eax, eax
.loop:
    test rdx, rdx
    jz .done
    mov r8b, [rsi]
    mov r9b, [rdi]
    xor r8b, r9b
    and r8b, cl
    xor r9b, r8b
    mov [rdi], r9b
    inc rsi
    inc rdi
    dec rdx
    jmp .loop
.done:
    xor eax, eax
    ret

; crypto_ct_zero - overwrite a buffer with zeros (compiler-barrier style).
; in:  RDI = buf, RSI = len
; out: RAX = 0
; clobbers: RAX, RCX, RDI.
crypto_ct_zero:
    mov rcx, rsi
    xor eax, eax
    rep stosb
    xor eax, eax
    ret

