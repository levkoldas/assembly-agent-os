; inet_csum.asm - Internet checksum, RFC 1071 (see inet_csum.inc).
;
; Algorithm: RFC 1071 sections 2(A)-(C): 64-bit end-around-carry
; accumulation of native words (deferred carries, byte-order independence),
; folded to 16 bits once per call. Eight bytes per add; O(len).

format ELF64
use64

include 'inet_csum.inc'

public inet_sum
public inet_pseudo4
public inet_pseudo6

section '.text' executable

; rax = 64-bit end-around sum -> eax folded 16-bit sum
macro csum_fold64 {
    mov rdx, rax
    shr rdx, 32
    mov eax, eax
    add rax, rdx                    ; <= 2^33
    mov rdx, rax
    shr rdx, 32
    mov eax, eax
    add eax, edx                    ; 32-bit, may carry once more
    adc eax, 0
    mov edx, eax
    shr edx, 16
    and eax, 0xFFFF
    add eax, edx
    mov edx, eax
    shr edx, 16
    and eax, 0xFFFF
    add eax, edx
}

; rdi = data, rsi = len, edx = folded accumulator -> eax folded sum
inet_sum:
    mov r8d, edx
    xor eax, eax
    mov rcx, rsi
    shr rcx, 3
    jz .tail
    clc
.qword:
    adc rax, [rdi]
    lea rdi, [rdi + 8]
    dec rcx                         ; dec preserves CF
    jnz .qword
    adc rax, 0
.tail:
    test esi, 4
    jz .two
    mov edx, [rdi]
    add rax, rdx
    adc rax, 0
    add rdi, 4
.two:
    test esi, 2
    jz .one
    movzx edx, word [rdi]
    add rax, rdx
    adc rax, 0
    add rdi, 2
.one:
    test esi, 1
    jz .acc
    movzx edx, byte [rdi]
    add rax, rdx
    adc rax, 0
.acc:
    add rax, r8
    adc rax, 0
    csum_fold64
    ret

; edi = src (host order), esi = dst (host order), edx = proto,
; ecx = transport length -> eax folded pseudo-header sum
inet_pseudo4:
    bswap edi
    bswap esi
    mov eax, edi
    mov r8d, esi
    add rax, r8
    shl edx, 8
    add rax, rdx
    movzx ecx, cx
    xchg cl, ch
    add rax, rcx
    csum_fold64
    ret

; rdi = src[16], rsi = dst[16], edx = next header, ecx = transport length
; -> eax folded pseudo-header sum
inet_pseudo6:
    xor eax, eax
    add rax, [rdi]
    adc rax, [rdi + 8]
    adc rax, [rsi]
    adc rax, [rsi + 8]
    adc rax, 0
    shl edx, 8
    add rax, rdx
    movzx ecx, cx
    xchg cl, ch
    add rax, rcx
    adc rax, 0
    csum_fold64
    ret
