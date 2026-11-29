; checksum.asm - IEEE CRC-32 and Adler-32 over immutable tables, and the
; combine operations that join checksums of adjacent pieces.
;
; The CRC table is emitted by the assembler.  Every routine is pure and
; retains nothing.

format ELF64
use64

include 'checksum.inc'

public crc32_ieee
public crc32_ieee_update
public adler32
public adler32_combine
public crc32_combine

section '.text' executable

; crc32_ieee_update(edi=running, rsi=data, rdx=len)
crc32_ieee_update:
    mov eax, edi
    test rsi, rsi
    jz .done
    test rdx, rdx
    jz .done
    xor ecx, ecx
.loop:
    movzx r8d, byte [rsi + rcx]
    xor r8b, al
    movzx r8d, r8b
    shr eax, 8
    xor eax, [crc32_ieee_table + r8*4]
    inc rcx
    cmp rcx, rdx
    jb .loop
.done:
    ret

; crc32_ieee(rdi=data, rsi=len)
crc32_ieee:
    mov rdx, rsi
    mov rsi, rdi
    mov edi, 0xFFFFFFFF
    sub rsp, 8
    call crc32_ieee_update
    add rsp, 8
    not eax
    ret

; adler32(rdi=data, rsi=len)
adler32:
    mov r8, rdi
    mov r9, rsi
    mov eax, 1
    xor edx, edx
    test r9, r9
    jz .done
.outer:
    mov r10d, ADLER_NMAX
    cmp r9, r10
    cmovb r10, r9
    mov r11d, r10d
.inner:
    movzx ecx, byte [r8]
    inc r8
    add eax, ecx
    add edx, eax
    dec r11d
    jnz .inner
    sub r9, r10
    push rdx
    mov ecx, ADLER_MOD
    xor edx, edx
    div ecx
    mov eax, edx
    pop rdx
    push rax
    mov eax, edx
    xor edx, edx
    div ecx
    pop rax
    test r9, r9
    jnz .outer
.done:
    shl edx, 16
    or eax, edx
    ret

; adler32_combine(edi=adler_a, esi=adler_b, rdx=len_b) -> EAX, the Adler-32
; of a||b from those of a and b (zlib adler32.c adler32_combine_): the sum
; of b's bytes shifts B by len_b * A_a - len_b, everything mod 65521.
adler32_combine:
    mov rax, rdx
    xor edx, edx
    mov ecx, ADLER_MOD
    div rcx                         ; edx = rem = len_b mod BASE
    mov r8d, edx
    mov eax, edi
    and eax, 0xFFFF                 ; sum1 = A_a
    mov r9d, eax
    mul r8d                         ; rem * A_a < 2^32
    div ecx
    mov r10d, edx                   ; sum2 = rem * A_a mod BASE
    mov eax, esi
    and eax, 0xFFFF
    lea r9d, [r9d + eax + ADLER_MOD - 1]   ; sum1 = A_a + A_b + BASE - 1
    mov eax, edi
    shr eax, 16
    add r10d, eax
    mov eax, esi
    shr eax, 16
    add r10d, eax
    add r10d, ADLER_MOD
    sub r10d, r8d                   ; sum2 += B_a + B_b + BASE - rem
    cmp r9d, ADLER_MOD
    jb .s1a
    sub r9d, ADLER_MOD
.s1a:
    cmp r9d, ADLER_MOD
    jb .s1b
    sub r9d, ADLER_MOD
.s1b:
    cmp r10d, 2 * ADLER_MOD
    jb .s2a
    sub r10d, 2 * ADLER_MOD
.s2a:
    cmp r10d, ADLER_MOD
    jb .s2b
    sub r10d, ADLER_MOD
.s2b:
    mov eax, r10d
    shl eax, 16
    or eax, r9d
    ret

; crc_multmodp(eax=a, edx=b) -> eax = a*b mod P, both polynomials in the
; reflected form with x^0 at bit 31 (zlib crc32.c multmodp).  a != 0.
; Clobbers ecx, edx, r8d, r9d.
crc_multmodp:
    mov ecx, 0x80000000             ; m
    xor r8d, r8d                    ; p
.loop:
    test eax, ecx
    jz .shift
    xor r8d, edx
    lea r9d, [ecx - 1]
    test eax, r9d
    jz .done
.shift:
    shr ecx, 1
    shr edx, 1
    jnc .loop
    xor edx, CRC32_IEEE_POLY
    jmp .loop
.done:
    mov eax, r8d
    ret

; crc32_combine(edi=crc_a, esi=crc_b, rdx=len_b) -> EAX, the CRC-32 of a||b
; (zlib crc32.c crc32_combine64): crc_a * x^(8 len_b) mod P xor crc_b,
; with x^(8 len_b) by square-and-multiply.
crc32_combine:
    push rbx
    push r12
    push r13
    mov r12, rdx                    ; remaining exponent bits of len_b
    mov ebx, 0x80000000             ; x^0
    mov r13d, 1 shl 23              ; x^8, squared per bit of len_b
.bits:
    test r12, r12
    jz .apply
    test r12, 1
    jz .square
    mov eax, r13d
    mov edx, ebx
    call crc_multmodp
    mov ebx, eax
.square:
    mov eax, r13d
    mov edx, r13d
    call crc_multmodp
    mov r13d, eax
    shr r12, 1
    jmp .bits
.apply:
    mov eax, ebx
    mov edx, edi
    call crc_multmodp
    xor eax, esi
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata' align 16
crc32_ieee_table:
repeat 256
    val = %-1
    repeat 8
        if val and 1
            val = (val shr 1) xor CRC32_IEEE_POLY
        else
            val = val shr 1
        end if
    end repeat
    dd val
end repeat
