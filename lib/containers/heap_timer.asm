; heap_timer.asm - intrusive 4-ary timer min-heap (contract: heap_timer.inc).
;
; Every move writes the moved record's stored index. No global state, no
; allocation; the caller serialises access to one context.

format ELF64
use64

include 'heap_timer.inc'

public htimer_init
public htimer_insert
public htimer_remove
public htimer_change
public htimer_min
public htimer_count

section '.text' executable

htimer_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    mov [rdi + HT_SLOTS], rsi
    mov dword [rdi + HT_COUNT], 0
    mov [rdi + HT_CAP], edx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

htimer_count:
    mov eax, [rdi + HT_COUNT]
    ret

htimer_min:
    xor eax, eax
    cmp dword [rdi + HT_COUNT], 0
    je .none
    mov rax, [rdi + HT_SLOTS]
    mov rax, [rax]
.none:
    ret

; precedes: CF-free compare. rsi=a, rdx=b -> ZF clear & result in eax 1 when
; a precedes b. Clobbers rax, rcx.
ht_less:
    mov rax, [rsi + HTIMER_DEADLINE]
    cmp rax, [rdx + HTIMER_DEADLINE]
    jb .yes
    ja .no
    mov rax, [rsi + HTIMER_TIE]
    cmp rax, [rdx + HTIMER_TIE]
    jb .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; rdi=ctx, rsi=record placed at position ecx: move it up until ordered,
; writing every displaced record's index. Clobbers rax, rcx, rdx, r8-r10.
ht_up:
    mov r8, [rdi + HT_SLOTS]
    mov r9d, ecx
.loop:
    test r9d, r9d
    jz .place
    lea r10d, [r9 - 1]
    shr r10d, 2                     ; parent
    mov rdx, [r8 + r10*8]
    call ht_less
    test eax, eax
    jz .place
    mov [r8 + r9*8], rdx            ; parent moves down
    mov [rdx + HTIMER_INDEX], r9d
    mov r9d, r10d
    jmp .loop
.place:
    mov [r8 + r9*8], rsi
    mov [rsi + HTIMER_INDEX], r9d
    ret

; rdi=ctx, rsi=record placed at position ecx: move it down.
; Clobbers rax, rcx, rdx, r8-r11.
ht_down:
    push rbx
    mov r8, [rdi + HT_SLOTS]
    mov r9d, ecx
.loop:
    lea r10d, [r9*4 + 1]            ; first child
    cmp r10d, [rdi + HT_COUNT]
    jae .place
    ; smallest of up to four children
    mov r11d, r10d
    lea ebx, [r10 + 4]
    cmp ebx, [rdi + HT_COUNT]
    jbe .scan
    mov ebx, [rdi + HT_COUNT]
.scan:
    inc r10d
    cmp r10d, ebx
    jae .chosen
    push rsi
    mov rsi, [r8 + r10*8]
    mov rdx, [r8 + r11*8]
    call ht_less
    pop rsi
    test eax, eax
    jz .scan
    mov r11d, r10d
    jmp .scan
.chosen:
    mov rdx, rsi
    push rsi
    mov rsi, [r8 + r11*8]
    call ht_less                    ; child precedes record?
    mov rdx, rsi
    pop rsi
    test eax, eax
    jz .place
    mov [r8 + r9*8], rdx
    mov [rdx + HTIMER_INDEX], r9d
    mov r9d, r11d
    jmp .loop
.place:
    mov [r8 + r9*8], rsi
    mov [rsi + HTIMER_INDEX], r9d
    pop rbx
    ret

htimer_insert:
    cmp dword [rsi + HTIMER_INDEX], HTIMER_NONE
    jne .bad
    mov ecx, [rdi + HT_COUNT]
    cmp ecx, [rdi + HT_CAP]
    jae .bad
    inc dword [rdi + HT_COUNT]
    call ht_up
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

htimer_remove:
    mov ecx, [rsi + HTIMER_INDEX]
    cmp ecx, HTIMER_NONE
    je .bad
    mov dword [rsi + HTIMER_INDEX], HTIMER_NONE
    mov eax, [rdi + HT_COUNT]
    dec eax
    mov [rdi + HT_COUNT], eax
    cmp ecx, eax
    je .ok
    ; the last record fills the hole, then moves whichever way it must
    mov r8, [rdi + HT_SLOTS]
    mov rsi, [r8 + rax*8]
    push rsi
    push rcx
    call ht_up
    pop rcx
    pop rsi
    cmp [rsi + HTIMER_INDEX], ecx
    jne .ok
    call ht_down
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

htimer_change:
    mov ecx, [rsi + HTIMER_INDEX]
    cmp ecx, HTIMER_NONE
    je .bad
    push rsi
    push rcx
    call ht_up
    pop rcx
    pop rsi
    cmp [rsi + HTIMER_INDEX], ecx
    jne .ok
    call ht_down
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret
