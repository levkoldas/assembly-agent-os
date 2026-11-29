; unicode_normalization.asm - Unicode NFD/NFC/NFKD/NFKC over UTF-8.

format ELF64
use64

include 'unicode_normalization.inc'

public unicode_normalize
public unicode_ccc
public unicode_compose
public unicode_decompose_pair

extrn utf8_decode
extrn utf8_encode

S_BASE = 0xAC00
L_BASE = 0x1100
V_BASE = 0x1161
T_BASE = 0x11A7
L_COUNT = 19
V_COUNT = 21
T_COUNT = 28
N_COUNT = 588
S_COUNT = 11172

section '.text' executable

; eax = canonical combining class of edi (0 if absent).
unicode_ccc:
    mov eax, edi
    xor r8d, r8d
    mov r9d, CCC_RANGE_COUNT - 1
    lea r10, [ccc_ranges]
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    imul ecx, 12
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    mov edx, [r10 + rcx + 4]
    cmp eax, edx
    ja .higher
    mov eax, [r10 + rcx + 8]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    xor eax, eax
    ret

; eax=offset into decomp_pool, edx=length, or eax=-1.
; rdi=cp, esi=1 to include compatibility mappings.
unicode_decomp_lookup:
    mov eax, edi
    xor r8d, r8d
    mov r9d, DECOMP_COUNT - 1
    lea r10, [decomp_index]
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    shl ecx, 4
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    ja .higher
    ; found; check compatibility flag
    cmp dword [r10 + rcx + 12], 0
    je .canonical
    test esi, esi
    jz .miss
.canonical:
    mov eax, [r10 + rcx + 4]
    mov edx, [r10 + rcx + 8]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    mov eax, -1
    xor edx, edx
    ret

; unicode_decompose_pair(edi=cp) -> eax first, edx second (0 for a singleton
; mapping), or eax=-1 when cp has no canonical decomposition.  One step of the
; canonical mapping (UnicodeData field 5 without a <tag>, which is never longer
; than two scalars) or the algorithmic Hangul step LV -> L V, LVT -> LV T
; (Unicode chapter 3.12).  O(log DECOMP_COUNT).
unicode_decompose_pair:
    mov eax, edi
    sub eax, S_BASE
    cmp eax, S_COUNT
    jae .table
    xor edx, edx
    mov ecx, T_COUNT
    div ecx
    test edx, edx
    jz .lv
    sub edi, edx
    mov eax, edi
    add edx, T_BASE
    ret
.lv:
    xor edx, edx
    mov ecx, V_COUNT
    div ecx
    lea eax, [eax + L_BASE]
    add edx, V_BASE
    ret
.table:
    xor esi, esi
    call unicode_decomp_lookup
    cmp eax, -1
    je .none
    lea r10, [decomp_pool]
    mov ecx, eax
    cmp edx, 2
    ja .none
    mov eax, [r10 + rcx*4]
    cmp edx, 2
    jb .single
    mov edx, [r10 + rcx*4 + 4]
    ret
.single:
    xor edx, edx
    ret
.none:
    mov eax, -1
    xor edx, edx
    ret

; eax=composite or -1.  rdi=first, rsi=second.
unicode_compose:
    ; Hangul L + V
    mov eax, edi
    sub eax, L_BASE
    cmp eax, L_COUNT
    jae .try_lv
    mov ecx, esi
    sub ecx, V_BASE
    cmp ecx, V_COUNT
    jae .try_lv
    imul eax, V_COUNT
    add eax, ecx
    imul eax, T_COUNT
    add eax, S_BASE
    ret
.try_lv:
    ; Hangul LV + T
    mov eax, edi
    sub eax, S_BASE
    cmp eax, S_COUNT
    jae .pair
    xor edx, edx
    mov ecx, T_COUNT
    div ecx
    test edx, edx
    jnz .pair
    mov eax, esi
    sub eax, T_BASE
    cmp eax, 1
    jb .pair
    cmp eax, T_COUNT
    jae .pair
    lea eax, [edi + eax]
    ret
.pair:
    push rbx
    mov eax, edi
    mov edx, esi
    xor r8d, r8d
    mov r9d, COMPOSE_COUNT - 1
    lea r10, [compose_pairs]
.loop:
    cmp r8d, r9d
    jg .miss
    mov ebx, r8d
    add ebx, r9d
    shr ebx, 1
    mov ecx, ebx
    imul ecx, 12
    cmp eax, [r10 + rcx + 0]
    jb .lower
    ja .higher
    cmp edx, [r10 + rcx + 4]
    jb .lower
    ja .higher
    mov eax, [r10 + rcx + 8]
    pop rbx
    ret
.lower:
    lea r9d, [ebx - 1]
    jmp .loop
.higher:
    lea r8d, [ebx + 1]
    jmp .loop
.miss:
    mov eax, -1
    pop rbx
    ret

; Append one scalar to work.  rdi=work, rsi=&pos, edx=cap, ecx=cp.
; eax=0 or 1 capacity.
unicode_append:
    mov eax, [rsi]
    cmp eax, edx
    jae .full
    mov [rdi + rax*4], ecx
    inc eax
    mov [rsi], eax
    xor eax, eax
    ret
.full:
    mov eax, 1
    ret

; Recursive decomposition.  eax=0, or 1 capacity, 2 depth.
; rdi=cp, rsi=work, rdx=&pos, rcx=cap, r8d=compat, r9d=depth.
unicode_decompose:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14d, r8d
    mov r15d, r9d
    cmp r15d, UN_MAX_DEPTH
    ja .depth
    ; Hangul syllables
    mov eax, ebx
    sub eax, S_BASE
    cmp eax, S_COUNT
    jae .lookup
    ; s = cp-SBase
    xor edx, edx
    mov ecx, N_COUNT
    div ecx
    ; eax = L index, edx = V/T remainder
    mov r10d, eax
    mov eax, edx
    xor edx, edx
    mov ecx, T_COUNT
    div ecx
    ; eax = V index, edx = T index
    mov r11d, eax
    mov [rsp + 0], edx
    lea ecx, [L_BASE + r10]
    mov rdi, rbp
    mov rsi, r12
    mov edx, r13d
    call unicode_append
    test eax, eax
    jnz .full
    lea ecx, [V_BASE + r11]
    mov rdi, rbp
    mov rsi, r12
    mov edx, r13d
    call unicode_append
    test eax, eax
    jnz .full
    mov eax, [rsp + 0]
    test eax, eax
    jz .ok
    lea ecx, [T_BASE + rax]
    mov rdi, rbp
    mov rsi, r12
    mov edx, r13d
    call unicode_append
    test eax, eax
    jnz .full
    jmp .ok
.lookup:
    mov rdi, rbx
    mov esi, r14d
    call unicode_decomp_lookup
    cmp eax, -1
    je .raw
    mov [rsp + 8], eax             ; offset
    mov [rsp + 12], edx            ; length
    mov dword [rsp + 16], 0        ; index
.loop:
    mov eax, [rsp + 16]
    cmp eax, [rsp + 12]
    jae .ok
    mov ecx, [rsp + 8]
    add ecx, eax
    lea rdx, [decomp_pool]
    mov edi, [rdx + rcx*4]
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8d, r14d
    lea r9d, [r15 + 1]
    call unicode_decompose
    test eax, eax
    jnz .out
    inc dword [rsp + 16]
    jmp .loop
.raw:
    mov rdi, rbp
    mov rsi, r12
    mov edx, r13d
    mov ecx, ebx
    call unicode_append
    test eax, eax
    jnz .full
.ok:
    xor eax, eax
    jmp .out
.full:
    mov eax, 1
    jmp .out
.depth:
    mov eax, 2
.out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rax=bytes or -1.  rdi=ctx, rsi=utf8, rdx=len.
unicode_normalize:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    test rbx, rbx
    jz .bad
    mov r13, [rbx + UN_WORK]
    test r13, r13
    jz .bad
    mov eax, [rbx + UN_WORKCAP]
    test eax, eax
    jz .bad
    mov [rsp + 56], eax
    mov r14, [rbx + UN_OUT]
    test r14, r14
    jz .bad
    mov r15, [rbx + UN_OUTCAP]
    mov eax, [rbx + UN_MODE]
    cmp eax, UN_NFKC
    ja .bad
    mov [rsp + 8], eax
    mov dword [rsp + 0], 0         ; work position
    mov qword [rsp + 16], 0        ; input offset
    ; Decompose every input scalar.
.decode:
    mov rax, [rsp + 16]
    cmp rax, r12
    jae .order
    lea rdi, [rbp + rax]
    mov rsi, r12
    sub rsi, rax
    call utf8_decode
    cmp rax, -1
    je .eutf8
    mov [rsp + 32], rdx            ; consumed
    mov rdi, rax
    mov rsi, r13
    lea rdx, [rsp + 0]
    mov ecx, [rsp + 56]
    mov r8d, [rsp + 8]
    shr r8d, 1                     ; NFKD/NFKC include compatibility
    xor r9d, r9d
    call unicode_decompose
    test eax, eax
    jz .next_scalar
    cmp eax, 2
    je .edepth
    jmp .ework
.next_scalar:
    mov rax, [rsp + 32]
    add [rsp + 16], rax
    jmp .decode

.order:
    ; Canonical ordering by combining class.
    mov eax, [rsp + 0]
    mov [rsp + 52], eax            ; n
    mov dword [rsp + 20], 1        ; i
.order_i:
    mov ecx, [rsp + 20]
    cmp ecx, [rsp + 52]
    jae .compose_start
    mov eax, [r13 + rcx*4]
    mov [rsp + 40], eax            ; c
    mov [rsp + 24], ecx            ; j
    mov edi, eax
    call unicode_ccc
    mov [rsp + 44], eax            ; ccc
    test eax, eax
    jz .order_next
.order_j:
    mov edx, [rsp + 24]
    test edx, edx
    jz .order_place
    mov eax, [r13 + rdx*4 - 4]
    mov [rsp + 48], eax
    mov edi, eax
    call unicode_ccc
    test eax, eax
    jz .order_place
    cmp eax, [rsp + 44]
    jbe .order_place
    mov edx, [rsp + 24]
    mov eax, [rsp + 48]
    mov [r13 + rdx*4], eax
    dec edx
    mov [rsp + 24], edx
    jmp .order_j
.order_place:
    mov edx, [rsp + 24]
    mov eax, [rsp + 40]
    mov [r13 + rdx*4], eax
.order_next:
    inc dword [rsp + 20]
    jmp .order_i

.compose_start:
    mov eax, [rsp + 8]
    test eax, 1
    jz .encode_start
    mov dword [rsp + 24], -1       ; starter
    mov dword [rsp + 28], 0        ; last ccc
    mov dword [rsp + 20], 0        ; i
.compose_i:
    mov ecx, [rsp + 20]
    cmp ecx, [rsp + 52]
    jae .compose_done
    mov eax, [r13 + rcx*4]
    mov [rsp + 40], eax            ; c
    mov edi, eax
    call unicode_ccc
    mov [rsp + 44], eax            ; ccc
    mov edx, [rsp + 24]
    cmp edx, -1
    je .compose_advance
    mov eax, [rsp + 28]
    test eax, eax
    jz .try_compose
    cmp eax, [rsp + 44]
    jae .compose_advance
.try_compose:
    mov edi, [r13 + rdx*4]
    mov esi, [rsp + 40]
    call unicode_compose
    cmp eax, -1
    je .compose_advance
    mov edx, [rsp + 24]
    mov [r13 + rdx*4], eax
    ; Shift left from i+1.
    mov edx, [rsp + 20]
.shift:
    lea eax, [rdx + 1]
    cmp eax, [rsp + 52]
    jae .shift_done
    mov eax, [r13 + rdx*4 + 4]
    mov [r13 + rdx*4], eax
    inc edx
    jmp .shift
.shift_done:
    dec dword [rsp + 52]
    jmp .compose_i
.compose_advance:
    mov eax, [rsp + 44]
    test eax, eax
    jnz .compose_nonstarter
    mov ecx, [rsp + 20]
    mov [rsp + 24], ecx
    mov dword [rsp + 28], 0
    jmp .compose_next
.compose_nonstarter:
    mov [rsp + 28], eax
.compose_next:
    inc dword [rsp + 20]
    jmp .compose_i
.compose_done:
    mov eax, [rsp + 52]
    mov [rsp + 0], eax

.encode_start:
    mov dword [rsp + 32], 0        ; output bytes
    mov dword [rsp + 20], 0        ; i
.encode:
    mov ecx, [rsp + 20]
    cmp ecx, [rsp + 52]
    jae .encode_done
    mov rax, r15
    mov ecx, [rsp + 32]
    sub rax, rcx
    cmp rax, 4
    jb .eout
    mov edx, [rsp + 20]
    mov edi, [r13 + rdx*4]
    mov ecx, [rsp + 32]
    lea rsi, [r14 + rcx]
    call utf8_encode
    test eax, eax
    jz .bad
    add [rsp + 32], eax
    inc dword [rsp + 20]
    jmp .encode
.encode_done:
    mov dword [rbx + UN_STATUS], UN_OK
    mov rax, [rsp + 32]
    jmp .out
.ework:
    mov eax, UN_EWORK
    jmp .fail
.eout:
    mov eax, UN_EOUT
    jmp .fail
.eutf8:
    mov eax, UN_EUTF8
    jmp .fail
.edepth:
    mov eax, UN_EDEPTH
    jmp .fail
.bad:
    mov eax, UN_EINVAL
.fail:
    test rbx, rbx
    jz .ret
    mov [rbx + UN_STATUS], eax
.ret:
    mov rax, -1
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
include 'unicode_normalization_data.inc'
