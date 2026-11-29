; span_split.inc - test span iterator (lib/base/span_iter.inc) that serves a
; contiguous buffer as pieces of a fixed size, optionally preceded each by an
; empty span.  The first span is always empty.  Include inside '.text' after
; span_iter.inc.
;
;   split_init(rdi=iterator, rsi=src, rdx=len, rcx=step, r8d=empty 0/1)
;   split_next: the iterator's NEXT

SS_POS    = DSPAN_SIZE
SS_LIMIT  = DSPAN_SIZE + 8
SS_STEP   = DSPAN_SIZE + 16
SS_EMPTY  = DSPAN_SIZE + 24
SS_TOGGLE = DSPAN_SIZE + 28
SS_SIZE   = DSPAN_SIZE + 32

split_init:
    mov [rdi + DSPAN_PTR], rsi
    mov [rdi + DSPAN_END], rsi
    lea rax, [split_next]
    mov [rdi + DSPAN_NEXT], rax
    mov [rdi + SS_POS], rsi
    add rsi, rdx
    mov [rdi + SS_LIMIT], rsi
    mov [rdi + SS_STEP], rcx
    mov [rdi + SS_EMPTY], r8d
    mov dword [rdi + SS_TOGGLE], 0
    ret

split_next:
    mov rsi, [rdi + SS_POS]
    cmp dword [rdi + SS_EMPTY], 0
    je .piece
    cmp dword [rdi + SS_TOGGLE], 0
    jne .piece
    mov dword [rdi + SS_TOGGLE], 1
    mov [rdi + DSPAN_PTR], rsi
    mov [rdi + DSPAN_END], rsi
    xor eax, eax
    ret
.piece:
    mov dword [rdi + SS_TOGGLE], 0
    mov rcx, [rdi + SS_LIMIT]
    sub rcx, rsi
    jz .end
    cmp rcx, [rdi + SS_STEP]
    cmova rcx, [rdi + SS_STEP]
    mov [rdi + DSPAN_PTR], rsi
    add rsi, rcx
    mov [rdi + DSPAN_END], rsi
    mov [rdi + SS_POS], rsi
    xor eax, eax
    ret
.end:
    mov eax, 1
    ret

; Split modes: mode 0 is contiguous; modes 1..8 pair each step with and
; without interleaved empty spans.
SPLIT_MODES = 9
split_steps: dq 1, 3, 7, 64
