; http_etag.asm - entity-tag list matching with weak/strong comparison.

format ELF64
use64

include 'http_etag.inc'

public http_etag_match

section '.text' executable

http_etag_match:
    test rdi, rdi
    jz .nomatch
    test rsi, rsi
    jz .nomatch
    test rdx, rdx
    jz .nomatch
    test rcx, rcx
    jz .nomatch
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rdi
    add r12, rsi
    jc .nomatch_pop
    mov r13, rdx
    mov r14, rcx
    mov r15d, r8d
    xor ebp, ebp                  ; current tag is weak
    cmp r14, 2
    jb .current_ready
    cmp byte [r13], 'W'
    jne .current_ready
    cmp byte [r13 + 1], '/'
    jne .current_ready
    add r13, 2
    sub r14, 2
    mov ebp, 1
.current_ready:
    test r14, r14
    jz .nomatch_pop

    mov r9, rbx
.list_loop:
.skip_ows:
    cmp r9, r12
    jae .nomatch_pop
    movzx eax, byte [r9]
    cmp al, ' '
    je .ows_one
    cmp al, 9
    jne .entity
.ows_one:
    inc r9
    jmp .skip_ows
.entity:
    cmp al, '*'
    jne .not_star
    inc r9
.star_tail:
    cmp r9, r12
    jae .match_pop
    movzx eax, byte [r9]
    cmp al, ' '
    je .star_one
    cmp al, 9
    jne .malformed
.star_one:
    inc r9
    jmp .star_tail
.not_star:
    xor r8d, r8d                  ; entity is weak
    cmp r9, r12
    jae .nomatch_pop
    cmp byte [r9], 'W'
    jne .entity_start
    lea rax, [r9 + 2]
    cmp rax, r12
    ja .not_weak
    cmp byte [r9 + 1], '/'
    jne .not_weak
    add r9, 2
    mov r8d, 1
.not_weak:
.entity_start:
    cmp r9, r12
    jae .nomatch_pop
    cmp byte [r9], '"'
    jne .malformed
    mov r10, r9                   ; entity start
    lea r11, [r9 + 1]
.scan_tag:
    cmp r11, r12
    jae .malformed
    movzx eax, byte [r11]
    cmp al, '"'
    je .tag_end
    cmp al, '\'
    jne .scan_next
    inc r11
    cmp r11, r12
    jae .malformed
.scan_next:
    inc r11
    jmp .scan_tag
.tag_end:
    inc r11                       ; past closing quote
    mov rcx, r11
    sub rcx, r10                  ; entity length including quotes
    test r15d, r15d
    jz .compare
    test r8d, r8d
    jnz .after_entity
    test ebp, ebp
    jnz .after_entity
.compare:
    cmp rcx, r14
    jne .after_entity
    mov rdi, r10
    mov rsi, r13
    repe cmpsb
    je .match_pop
.after_entity:
    mov r9, r11
.entity_tail:
    cmp r9, r12
    jae .nomatch_pop
    movzx eax, byte [r9]
    cmp al, ' '
    je .tail_ows
    cmp al, 9
    je .tail_ows
    cmp al, ','
    je .next_entity
    jmp .malformed
.tail_ows:
    inc r9
    jmp .entity_tail
.next_entity:
    inc r9
    jmp .list_loop

.malformed:
    ; Skip the remainder of this list element.
.skip_bad:
    cmp r9, r12
    jae .nomatch_pop
    cmp byte [r9], ','
    je .bad_comma
    inc r9
    jmp .skip_bad
.bad_comma:
    inc r9
    jmp .list_loop

.match_pop:
    mov eax, 1
    jmp .out
.nomatch_pop:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.nomatch:
    xor eax, eax
    ret
