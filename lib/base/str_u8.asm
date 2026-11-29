; str_u8.asm - byte-string length, equality and ordering.
;
; See str_u8.inc for the contracts.  The loops are byte-serial: callers pass
; short names and command words, and a bounded scan must not read past cap.

format ELF64
use64

include 'str_u8.inc'

public str_len
public str_nlen
public str_eq
public mem_cmp
public str_prefix_ci

section '.text' executable

; str_len(rdi=s) -> rax
str_len:
    xor eax, eax
.next:
    cmp byte [rdi + rax], 0
    je .done
    inc rax
    jmp .next
.done:
    ret

; str_nlen(rdi=s, rsi=cap) -> rax
str_nlen:
    xor eax, eax
.next:
    cmp rax, rsi
    jae .done
    cmp byte [rdi + rax], 0
    je .done
    inc rax
    jmp .next
.done:
    ret

; str_eq(rdi=a, rsi=b) -> eax 1 equal, 0 different
str_eq:
    push rcx
    push rdx
    xor ecx, ecx
.next:
    mov al, [rdi + rcx]
    mov dl, [rsi + rcx]
    cmp al, dl
    jne .different
    inc rcx
    test al, al
    jnz .next
    mov eax, 1
    pop rdx
    pop rcx
    ret
.different:
    xor eax, eax
    pop rdx
    pop rcx
    ret

; mem_cmp(rdi=a, rsi=b, rdx=n) -> eax -1, 0 or 1
mem_cmp:
    push rcx
    push rbx
    xor ecx, ecx
.next:
    cmp rcx, rdx
    jae .equal
    mov al, [rdi + rcx]
    mov bl, [rsi + rcx]
    inc rcx
    cmp al, bl
    je .next
    sbb eax, eax                    ; -1 when a < b, 0 when a > b
    or eax, 1                       ; -1 or 1
    pop rbx
    pop rcx
    ret
.equal:
    xor eax, eax
    pop rbx
    pop rcx
    ret

; str_prefix_ci(rdi=s, rsi=p) -> eax 1 prefix, 0 not
str_prefix_ci:
    push rcx
    push rdx
    xor ecx, ecx
.next:
    mov al, [rsi + rcx]
    test al, al
    jz .yes
    mov dl, [rdi + rcx]
    inc rcx
    lea eax, [eax - 'A']
    cmp al, 'Z' - 'A'
    ja .p_folded
    add al, 32
.p_folded:
    add al, 'A'
    lea edx, [edx - 'A']
    cmp dl, 'Z' - 'A'
    ja .s_folded
    add dl, 32
.s_folded:
    add dl, 'A'
    cmp al, dl
    je .next
    xor eax, eax
    pop rdx
    pop rcx
    ret
.yes:
    mov eax, 1
    pop rdx
    pop rcx
    ret
