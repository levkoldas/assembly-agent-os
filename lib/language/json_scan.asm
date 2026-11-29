; json_scan.asm - SSE2 structural byte classification with escaped quotes.
;
; Quote/backslash/structural candidates are produced with pcmpeqb and
; pmovmskb. Escaped quotes are resolved by counting the immediate backslash
; run, including the trailing-run parity carried from the previous block.
; A bitwise prefix XOR then yields the in-string mask used to suppress
; structural bytes inside strings.

format ELF64
use64

include 'json_scan.inc'

public json_scan_block

section '.text' executable

json_scan_block:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    movdqu xmm0, [rdi]
    ; Quote mask.
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [quote_byte]
    pmovmskb r8d, xmm1               ; r8w = quote mask
    ; Backslash mask.
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [bslash_byte]
    pmovmskb r9d, xmm1               ; r9w = backslash mask
    ; Structural candidates: { } [ ] : ,
    xor r10d, r10d
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [brace_open]
    pmovmskb eax, xmm1
    or r10d, eax
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [brace_close]
    pmovmskb eax, xmm1
    or r10d, eax
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [bracket_open]
    pmovmskb eax, xmm1
    or r10d, eax
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [bracket_close]
    pmovmskb eax, xmm1
    or r10d, eax
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [colon_byte]
    pmovmskb eax, xmm1
    or r10d, eax
    movdqa xmm1, xmm0
    pcmpeqb xmm1, [comma_byte]
    pmovmskb eax, xmm1
    or r10d, eax
    and r10d, 0xFFFF

    ; Resolve unescaped quotes into r11w.
    xor r11d, r11d
    mov r12d, r8d                    ; remaining quote bits
    mov r13d, [rsi + JS_BACKSLASH_PARITY]
.quote_loop:
    test r12d, r12d
    jz .quotes_done
    bsf ebx, r12d
    btr r12d, ebx
    xor eax, eax                    ; run length
    mov ecx, ebx
    dec ecx
.count:
    test ecx, ecx
    js .count_done
    bt r9d, ecx
    jnc .count_done
    inc eax
    dec ecx
    jmp .count
.count_done:
    test ecx, ecx
    jns .parity_ready
    xor eax, r13d                   ; run reaches previous block
.parity_ready:
    test eax, 1
    jnz .quote_next
    bts r11d, ebx
.quote_next:
    jmp .quote_loop
.quotes_done:

    ; Prefix XOR of unescaped quote bits.
    mov eax, r11d
    mov ecx, eax
    shl ecx, 1
    xor eax, ecx
    mov ecx, eax
    shl ecx, 2
    xor eax, ecx
    mov ecx, eax
    shl ecx, 4
    xor eax, ecx
    mov ecx, eax
    shl ecx, 8
    xor eax, ecx
    and eax, 0xFFFF
    ; inside_mask = (prefix << 1) XOR all-ones when starting inside.
    mov ecx, eax
    shl ecx, 1
    and ecx, 0xFFFF
    cmp dword [rsi + JS_IN_STRING], 0
    je .inside_ready
    xor ecx, 0xFFFF
.inside_ready:
    not ecx
    and ecx, 0xFFFF                 ; bytes outside strings
    mov r14d, r10d
    and r14d, ecx                   ; structural bytes outside strings

    ; Next block state.
    shr eax, 15
    mov r15d, [rsi + JS_IN_STRING]
    xor r15d, eax
    mov [rdx + JSO_IN_STRING_AFTER], r15d
    mov [rsi + JS_IN_STRING], r15d
    ; Trailing backslash-run parity.
    xor eax, eax
    mov ecx, 15
.trail:
    test ecx, ecx
    js .trail_all
    bt r9d, ecx
    jnc .trail_done
    inc eax
    dec ecx
    jmp .trail
.trail_all:
    xor eax, r13d
.trail_done:
    and eax, 1
    mov [rdx + JSO_BACKSLASH_PARITY], eax
    mov [rsi + JS_BACKSLASH_PARITY], eax
    mov [rdx + JSO_QUOTE_MASK], r11w
    mov [rdx + JSO_STRUCT_MASK], r14w
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

section '.rodata' align 16
quote_byte:    times 16 db 0x22
bslash_byte:   times 16 db 0x5C
brace_open:    times 16 db '{'
brace_close:   times 16 db '}'
bracket_open:  times 16 db '['
bracket_close: times 16 db ']'
colon_byte:    times 16 db ':'
comma_byte:    times 16 db ','
