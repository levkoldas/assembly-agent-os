; bits_u64.asm - boolean set operations over caller-owned u64 words.
;
; Pure library: no writable module state.

format ELF64
use64

include 'bits_u64.inc'

public bits_u64_popcount
public bits_u64_set
public bits_u64_clear
public bits_u64_toggle
public bits_u64_test
public bits_u64_and
public bits_u64_or
public bits_u64_xor
public bits_u64_andnot
public bits_u64_first_set
public bits_u64_next_set

section '.text' executable

; bits_u64_popcount: rdi words, rsi nbits -> rax
bits_u64_popcount:
    xor eax, eax
    test rsi, rsi
    jz .done
    test rdi, rdi
    jz .done
    mov rdx, rsi
    add rdx, 63
    shr rdx, 6                       ; end words
    mov rcx, rsi
    and ecx, 63
    mov r8, -1
    jz .mask_ready
    mov r8, 1
    shl r8, cl
    dec r8
.mask_ready:
    xor r9d, r9d
.loop:
    mov r10, [rdi + r9*8]
    lea r11, [r9 + 1]
    cmp r11, rdx
    jne .count
    cmp rcx, 0
    je .count
    and r10, r8
.count:
    popcnt r10, r10
    add rax, r10
    inc r9
    cmp r9, rdx
    jb .loop
.done:
    ret

; Shared single-bit operations.
; rdi words, rsi nbits, rdx bit, r8d required nonnull flag (unused here)
bits_u64_set:
    mov r9d, 0
    jmp bitop
bits_u64_clear:
    mov r9d, 1
    jmp bitop
bits_u64_toggle:
    mov r9d, 2
bitop:
    cmp rdx, rsi
    jae .range
    test rdi, rdi
    jz .range
    mov rax, rdx
    shr rax, 6
    mov ecx, edx
    and ecx, 63
    cmp r9d, 1
    je .clear
    cmp r9d, 2
    je .toggle
    bts qword [rdi + rax*8], rcx
    xor eax, eax
    ret
.clear:
    btr qword [rdi + rax*8], rcx
    xor eax, eax
    ret
.toggle:
    btc qword [rdi + rax*8], rcx
    xor eax, eax
    ret
.range:
    mov eax, BITS_U64_ERANGE
    ret

; bits_u64_test: rdi words, rsi nbits, rdx bit -> eax 1/0/-1
bits_u64_test:
    cmp rdx, rsi
    jae .bad
    test rdi, rdi
    jz .bad
    mov rax, rdx
    shr rax, 6
    mov ecx, edx
    and ecx, 63
    bt qword [rdi + rax*8], rcx
    setc al
    movzx eax, al
    ret
.bad:
    mov rax, -1
    ret

; Binary set operations.  The selected operation is in r8d:
; 0 and, 1 or, 2 xor, 3 and-not.
bits_u64_and:
    mov r8d, 0
    jmp bit_binary
bits_u64_or:
    mov r8d, 1
    jmp bit_binary
bits_u64_xor:
    mov r8d, 2
    jmp bit_binary
bits_u64_andnot:
    mov r8d, 3
bit_binary:
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rsi, rdi
    mov rdi, rdx                     ; rdi = out
    mov rdx, rcx                     ; rdx = nbits
    test rdx, rdx
    jz .ok
    test rbx, rbx
    jz .bad
    test r12, r12
    jz .bad
    test rdi, rdi
    jz .bad
    mov r9, rdx
    add r9, 63
    shr r9, 6                        ; end words
    mov r10, rdx
    and r10d, 63
    mov r11, -1
    jz .mask_ready
    mov r11, 1
    mov ecx, r10d
    shl r11, cl
    dec r11
.mask_ready:
    xor ecx, ecx
.loop:
    mov rax, [rbx + rcx*8]
    mov rdx, [r12 + rcx*8]
    cmp r8d, 0
    je .and
    cmp r8d, 1
    je .or
    cmp r8d, 2
    je .xor
    not rdx
    and rax, rdx
    jmp .store
.and:
    and rax, rdx
    jmp .store
.or:
    or rax, rdx
    jmp .store
.xor:
    xor rax, rdx
.store:
    mov [rdi + rcx*8], rax
    inc rcx
    cmp rcx, r9
    jb .loop
    ; clear tail bits in the final word
    test r10, r10
    jz .ok
    and qword [rdi + r9*8 - 8], r11
.ok:
    xor eax, eax
    jmp .ret
.bad:
    mov eax, BITS_U64_EINVAL
.ret:
    pop r12
    pop rbx
    ret

; bits_u64_first_set: rdi words, rsi nbits -> rax
bits_u64_first_set:
    test rsi, rsi
    jz .none
    test rdi, rdi
    jz .none
    mov rdx, rsi
    add rdx, 63
    shr rdx, 6
    mov rcx, rsi
    and ecx, 63
    mov r8, -1
    jz .mask_ready
    mov r8, 1
    shl r8, cl
    dec r8
.mask_ready:
    xor r9d, r9d
.loop:
    mov rax, [rdi + r9*8]
    lea r10, [r9 + 1]
    cmp r10, rdx
    jne .check
    cmp rcx, 0
    je .check
    and rax, r8
.check:
    test rax, rax
    jnz .found
    inc r9
    cmp r9, rdx
    jb .loop
.none:
    mov rax, -1
    ret
.found:
    bsf rax, rax
    shl r9, 6
    add rax, r9
    ret

; bits_u64_next_set: rdi words, rsi nbits, rdx from -> rax
bits_u64_next_set:
    cmp rdx, rsi
    jae .none
    test rdi, rdi
    jz .none
    push rbx
    mov rbx, rdx
    mov r9, rsi
    add r9, 63
    shr r9, 6                       ; end words
    mov r10, rsi
    and r10d, 63
    mov r11, -1
    jz .mask_ready
    mov r11, 1
    mov ecx, r10d
    shl r11, cl
    dec r11
.mask_ready:
    mov rsi, rbx
    shr rsi, 6                       ; start word
    mov r8, rsi
    mov rcx, rbx
    and ecx, 63
.loop:
    mov rax, [rdi + r8*8]
    cmp r8, rsi
    jne .not_first
    mov rdx, -1
    shl rdx, cl
    and rax, rdx
.not_first:
    lea rdx, [r8 + 1]
    cmp rdx, r9
    jne .check
    test r10, r10
    jz .check
    and rax, r11
.check:
    test rax, rax
    jnz .found
    inc r8
    cmp r8, r9
    jb .loop
    pop rbx
.none:
    mov rax, -1
    ret
.found:
    bsf rax, rax
    shl r8, 6
    add rax, r8
    pop rbx
    ret
