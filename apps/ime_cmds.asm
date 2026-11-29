; ime_cmds.asm - bounded native input composition application adapter.
;
; See apps/ime_cmds.inc for signatures, the document record and status codes.
; The composition itself lives in lib/text/composition_u32.asm; this file only
; supplies app-level dispatch and one-edit insertion into a caller-owned UTF-8
; span.  No allocation, no globals, no command registry.

format ELF64
use64

include 'lib/text/composition_u32.inc'
include 'apps/ime_cmds.inc'

public app_ime_key
public app_ime_text
public app_ime_focus
public app_ime_status
public app_ime_commit
public app_ime_cancel

extrn composition_key
extrn composition_text
extrn composition_focus
extrn composition_status
extrn composition_reset
extrn composition_pending_len
extrn composition_commit
extrn grapheme_state_init
extrn grapheme_next

section '.text' executable

; rdi = composition, esi = key token.
app_ime_key:
    jmp composition_key

; rdi = composition, esi = Unicode scalar.
app_ime_text:
    jmp composition_text

; rdi = composition, rsi = owner, rdx = token.
app_ime_focus:
    call composition_focus
    test eax, eax
    js .args
    xor eax, eax
    ret
.args:
    mov eax, IME_E_ARGS
    ret

; rdi = composition, rsi = status record.
app_ime_status:
    test rdi, rdi
    jz .args
    test rsi, rsi
    jz .args
    call composition_status
    test eax, eax
    js .args
    xor eax, eax
    ret
.args:
    mov eax, IME_E_ARGS
    ret

; rdi = composition.  Cancel is idempotent.
app_ime_cancel:
    test rdi, rdi
    jz .args
    call composition_reset
    test eax, eax
    js .args
    xor eax, eax
    ret
.args:
    mov eax, IME_E_ARGS
    ret

; rdi = UTF-8 buffer, esi = length, edx = cursor -> eax 1 if the cursor is a
; grapheme boundary at or before the end, else 0.
app_doc_boundary:
    test edx, edx
    jz .ok
    cmp edx, esi
    ja .bad
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 32
    mov rbx, rdi
    mov ebp, esi
    mov r12d, edx
    lea rdi, [rsp]
    call grapheme_state_init
    xor r13d, r13d
.loop:
    cmp r13d, r12d
    jae .boundary_ok
    mov rdi, rbx
    mov esi, ebp
    mov edx, r13d
    lea rcx, [rsp]
    call grapheme_next
    cmp rax, -1
    je .boundary_bad
    cmp rax, r12
    ja .boundary_bad
    mov r13d, eax
    jmp .loop
.boundary_ok:
    mov eax, 1
    jmp .out
.boundary_bad:
    xor eax, eax
.out:
    add rsp, 32
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; rdi = composition, rsi = document record.
app_ime_commit:
    test rdi, rdi
    jz .args
    test rsi, rsi
    jz .args
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, [r12 + ID_BUF]
    mov r14d, [r12 + ID_CAP]
    mov r15d, [r12 + ID_LEN]
    mov eax, [r12 + ID_CURSOR]
    mov [rsp + 8], rax             ; cursor
    cmp r15d, r14d
    ja .doc_cap
    cmp eax, r15d
    ja .doc_cap
    test r14d, r14d
    jz .buffer_ok
    test r13, r13
    jz .args_out
.buffer_ok:
    mov rdi, rbx
    call composition_pending_len
    cmp rax, 0
    jl .state
    mov rbp, rax
    test rax, rax
    jz .zero
    mov r14d, [rsp + 8]            ; cursor
    mov ecx, [r12 + ID_CAP]
    sub ecx, r15d
    cmp ebp, ecx
    ja .doc_cap
    mov rdi, r13
    mov esi, r15d
    mov edx, r14d
    call app_doc_boundary
    test eax, eax
    jz .boundary
    mov ecx, r15d
    sub ecx, r14d
    jz .copy
    mov edi, r15d
    dec edi
    add edi, ebp
    lea rdi, [r13 + rdi]
    mov esi, r15d
    dec esi
    lea rsi, [r13 + rsi]
.shift:
    mov al, [rsi]
    mov [rdi], al
    dec rsi
    dec rdi
    dec ecx
    jnz .shift
.copy:
    mov rdi, rbx
    lea rsi, [r13 + r14]
    mov edx, [r12 + ID_CAP]
    sub edx, r14d
    call composition_commit
    cmp rax, rbp
    jne .state
    add r15d, ebp
    add r14d, ebp
    mov [r12 + ID_LEN], r15d
    mov [r12 + ID_CURSOR], r14d
    xor eax, eax
    mov rdx, rbp
    jmp .out
.zero:
    xor eax, eax
    xor edx, edx
    jmp .out
.doc_cap:
    mov eax, IME_E_DOC_CAP
    xor edx, edx
    jmp .out
.boundary:
    mov eax, IME_E_BOUNDARY
    xor edx, edx
    jmp .out
.state:
    mov eax, IME_E_STATE
    xor edx, edx
    jmp .out
.args_out:
    mov eax, IME_E_ARGS
    xor edx, edx
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.args:
    mov eax, IME_E_ARGS
    xor edx, edx
    ret
