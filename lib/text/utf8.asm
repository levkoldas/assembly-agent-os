; utf8.asm - strict UTF-8 scalar validation, decoding and encoding.
;
; Pure library: no writable state, no external calls.
;
; utf8_decode_replace implements the Unicode 18.0.0 chapter 3.9 practice
; "U+FFFD Substitution of Maximal Subparts" (Table 3-8): every maximal
; subpart of an ill-formed sequence becomes exactly one U+FFFD, so the
; scalar sequence and its byte offsets are those the WHATWG Encoding
; Standard and HarfBuzz's hb_buffer_add_utf8 produce.  O(len), no state.

format ELF64
use64

include 'utf8.inc'

public utf8_valid
public utf8_valid_simd
public utf8_decode
public utf8_encode
public utf8_count
public utf8_decode_replace

section '.text' executable

; utf8_valid: rdi ptr, rsi len -> eax 1 valid / 0 invalid (strict)
utf8_valid:
    xor eax, eax
    xor ecx, ecx
.loop:
    cmp rcx, rsi
    jae .ok
    movzx edx, byte [rdi + rcx]
    cmp edx, 0x80
    jb .one
    cmp edx, 0xC2
    jb .bad
    cmp edx, 0xE0
    jb .two
    cmp edx, 0xF0
    jb .three
    cmp edx, 0xF5
    jb .four
    jmp .bad
.one:
    inc rcx
    jmp .loop
.two:
    lea r8, [rcx + 2]
    cmp r8, rsi
    ja .bad
    movzx r9d, byte [rdi + rcx + 1]
    mov r10d, r9d
    and r10d, 0xC0
    cmp r10d, 0x80
    jne .bad
    add rcx, 2
    jmp .loop
.three:
    lea r8, [rcx + 3]
    cmp r8, rsi
    ja .bad
    movzx r9d, byte [rdi + rcx + 1]
    mov r10d, r9d
    and r10d, 0xC0
    cmp r10d, 0x80
    jne .bad
    movzx r11d, byte [rdi + rcx + 2]
    mov r10d, r11d
    and r10d, 0xC0
    cmp r10d, 0x80
    jne .bad
    cmp edx, 0xE0
    jne .chk_ed
    cmp r9d, 0xA0
    jb .bad
.chk_ed:
    cmp edx, 0xED
    jne .ok3
    cmp r9d, 0xA0
    jae .bad
.ok3:
    add rcx, 3
    jmp .loop
.four:
    lea r8, [rcx + 4]
    cmp r8, rsi
    ja .bad
    movzx r9d, byte [rdi + rcx + 1]
    mov r10d, r9d
    and r10d, 0xC0
    cmp r10d, 0x80
    jne .bad
    movzx r11d, byte [rdi + rcx + 2]
    mov r10d, r11d
    and r10d, 0xC0
    cmp r10d, 0x80
    jne .bad
    movzx r11d, byte [rdi + rcx + 3]
    mov r10d, r11d
    and r10d, 0xC0
    cmp r10d, 0x80
    jne .bad
    cmp edx, 0xF0
    jne .chk_f4
    cmp r9d, 0x90
    jb .bad
.chk_f4:
    cmp edx, 0xF4
    jne .ok4
    cmp r9d, 0x90
    jae .bad
.ok4:
    add rcx, 4
    jmp .loop
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; utf8_valid_simd: rdi ptr, rsi len -> eax 1/0
; SSE2 ASCII fast path; any non-ASCII block defers to the strict scalar
; validator, so all overlong/surrogate/range rules remain centralized.
utf8_valid_simd:
    cmp rsi, 16
    jb utf8_valid
    lea rcx, [rdi + rsi - 15]
.block:
    cmp rdi, rcx
    jae utf8_valid
    movdqu xmm0, [rdi]
    pmovmskb eax, xmm0
    test eax, eax
    jnz utf8_valid
    add rdi, 16
    sub rsi, 16
    jmp .block

; Invalid or truncated input yields rax = -1, rdx = 0.
utf8_decode:
    test rsi, rsi
    jz .bad
    movzx ecx, byte [rdi]
    cmp ecx, 0x80
    jb .one
    cmp ecx, 0xC2
    jb .bad
    cmp ecx, 0xE0
    jb .two
    cmp ecx, 0xF0
    jb .three
    cmp ecx, 0xF5
    jb .four
    jmp .bad
.one:
    mov eax, ecx
    mov edx, 1
    ret
.two:
    cmp rsi, 2
    jb .bad
    movzx r8d, byte [rdi + 1]
    mov r9d, r8d
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .bad
    and ecx, 0x1F
    shl ecx, 6
    and r8d, 0x3F
    or ecx, r8d
    mov eax, ecx
    mov edx, 2
    ret
.three:
    cmp rsi, 3
    jb .bad
    movzx r8d, byte [rdi + 1]
    mov r9d, r8d
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .bad
    movzx r10d, byte [rdi + 2]
    mov r9d, r10d
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .bad
    cmp ecx, 0xE0
    jne .chk_ed
    cmp r8d, 0xA0
    jb .bad
.chk_ed:
    cmp ecx, 0xED
    jne .enc3
    cmp r8d, 0xA0
    jae .bad
.enc3:
    and ecx, 0x0F
    shl ecx, 12
    and r8d, 0x3F
    shl r8d, 6
    or ecx, r8d
    and r10d, 0x3F
    or ecx, r10d
    mov eax, ecx
    mov edx, 3
    ret
.four:
    cmp rsi, 4
    jb .bad
    movzx r8d, byte [rdi + 1]
    mov r9d, r8d
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .bad
    movzx r10d, byte [rdi + 2]
    mov r9d, r10d
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .bad
    movzx r11d, byte [rdi + 3]
    mov r9d, r11d
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .bad
    cmp ecx, 0xF0
    jne .chk_f4
    cmp r8d, 0x90
    jb .bad
.chk_f4:
    cmp ecx, 0xF4
    jne .enc4
    cmp r8d, 0x90
    jae .bad
.enc4:
    and ecx, 0x07
    shl ecx, 18
    and r8d, 0x3F
    shl r8d, 12
    or ecx, r8d
    and r10d, 0x3F
    shl r10d, 6
    or ecx, r10d
    and r11d, 0x3F
    or ecx, r11d
    mov eax, ecx
    mov edx, 4
    ret
.bad:
    mov rax, -1
    xor edx, edx
    ret

; utf8_encode: rdi code point, rsi destination -> rax bytes written (0 invalid)
utf8_encode:
    cmp rdi, 0x10FFFF
    ja .bad
    cmp rdi, 0xD800
    jb .okcp
    cmp rdi, 0xDFFF
    jbe .bad
.okcp:
    cmp rdi, 0x80
    jb .one
    cmp rdi, 0x800
    jb .two
    cmp rdi, 0x10000
    jb .three
    ; four bytes
    mov eax, edi
    shr eax, 18
    or eax, 0xF0
    mov [rsi], al
    mov eax, edi
    shr eax, 12
    and eax, 0x3F
    or eax, 0x80
    mov [rsi + 1], al
    mov eax, edi
    shr eax, 6
    and eax, 0x3F
    or eax, 0x80
    mov [rsi + 2], al
    mov eax, edi
    and eax, 0x3F
    or eax, 0x80
    mov [rsi + 3], al
    mov eax, 4
    ret
.one:
    mov [rsi], dil
    mov eax, 1
    ret
.two:
    mov eax, edi
    shr eax, 6
    or eax, 0xC0
    mov [rsi], al
    mov eax, edi
    and eax, 0x3F
    or eax, 0x80
    mov [rsi + 1], al
    mov eax, 2
    ret
.three:
    mov eax, edi
    shr eax, 12
    or eax, 0xE0
    mov [rsi], al
    mov eax, edi
    shr eax, 6
    and eax, 0x3F
    or eax, 0x80
    mov [rsi + 1], al
    mov eax, edi
    and eax, 0x3F
    or eax, 0x80
    mov [rsi + 2], al
    mov eax, 3
    ret
.bad:
    xor eax, eax
    ret

; utf8_count: rdi ptr, rsi len -> rax code points or -1 invalid
utf8_count:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    xor ebx, ebx
    xor r14d, r14d
.loop:
    cmp rbx, r13
    jae .done
    lea rdi, [r12 + rbx]
    mov rsi, r13
    sub rsi, rbx
    call utf8_decode
    cmp rax, -1
    je .bad
    inc r14
    add rbx, rdx
    jmp .loop
.done:
    mov rax, r14
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; utf8_decode_replace: rdi ptr, rsi len (< 2^32), rdx u32 code-point output,
; rcx u32 byte-offset output (both >= len entries) -> rax scalar count.
utf8_decode_replace:
    push rbx
    push r12
    push r13
    mov r12, rdx
    mov r13, rcx
    xor ecx, ecx                          ; byte offset
    xor edx, edx                          ; scalar count
.next:
    cmp rcx, rsi
    jae .done
    mov [r13 + rdx*4], ecx
    movzx eax, byte [rdi + rcx]
    cmp eax, 0x80
    jb .one
    mov r9d, 0x80                         ; second-byte lower bound
    mov r10d, 0xBF                        ; second-byte upper bound
    cmp eax, 0xC2
    jb .bad1
    cmp eax, 0xE0
    jb .two
    cmp eax, 0xF0
    jb .three
    cmp eax, 0xF5
    jae .bad1
    mov r11d, 3
    and eax, 0x07
    cmp byte [rdi + rcx], 0xF0
    jne .f4
    mov r9d, 0x90
.f4:
    cmp byte [rdi + rcx], 0xF4
    jne .multi
    mov r10d, 0x8F
    jmp .multi
.three:
    mov r11d, 2
    and eax, 0x0F
    cmp byte [rdi + rcx], 0xE0
    jne .t1
    mov r9d, 0xA0
.t1:
    cmp byte [rdi + rcx], 0xED
    jne .multi
    mov r10d, 0x9F
    jmp .multi
.two:
    mov r11d, 1
    and eax, 0x1F
.multi:
    lea r8, [rcx + 1]
.cont:
    cmp r8, rsi
    jae .badn
    movzx ebx, byte [rdi + r8]
    cmp ebx, r9d
    jb .badn
    cmp ebx, r10d
    ja .badn
    shl eax, 6
    and ebx, 0x3F
    or eax, ebx
    mov r9d, 0x80
    mov r10d, 0xBF
    inc r8
    dec r11d
    jnz .cont
    mov [r12 + rdx*4], eax
    mov rcx, r8
    inc edx
    jmp .next
.badn:
    mov dword [r12 + rdx*4], 0xFFFD
    mov rcx, r8
    inc edx
    jmp .next
.bad1:
    mov dword [r12 + rdx*4], 0xFFFD
    inc rcx
    inc edx
    jmp .next
.one:
    mov [r12 + rdx*4], eax
    inc rcx
    inc edx
    jmp .next
.done:
    mov eax, edx
    pop r13
    pop r12
    pop rbx
    ret
